import "dart:async";
import "dart:developer" as dev show log;
import "dart:io";

import "package:flutter/material.dart";
import "package:flutter/services.dart";
import "package:flutter_inappwebview/flutter_inappwebview.dart";
import "package:media_kit/media_kit.dart";
import "package:media_kit_video/media_kit_video.dart";

import "../core/api_client.dart";
import "../core/app_paths.dart";
import "../core/bangumi.dart";
import "../core/danmaku.dart";
import "../core/decode_pref.dart";
import "../core/download_manager.dart";
import "../core/hls_ad_filter.dart";
import "../core/local_store.dart";
import "../core/play_tuning.dart";
import "../core/quips.dart";
import "../core/shader_tier.dart";
import "../core/vod_api.dart";
import "../core/watch_progress.dart";
import "../models/anime.dart";
import "../widgets/danmaku_layer.dart";
import "../widgets/manga_ui.dart";
import "../widgets/meteor_quip.dart";
import "detail_page.dart";

/// 一条可切换的片源
///
/// 直链 (url) 已解析时直接用; 只有 id/line/ep 时播放页会按需向
/// `/api/anime/play` 现场解析。page 是该线路的播放页地址, 直链失效时
/// 交给无头 WebView 去截真实视频流。
class PlaySource {
  const PlaySource({
    required this.label,
    this.url = "",
    this.page = "",
    this.id = "",
    this.line = "",
    this.ep = "",
  });

  final String label;
  final String url;
  final String page;
  final String id;
  final String line;
  final String ep;

  PlaySource resolved(String u, String p) => PlaySource(
        label: label,
        url: u,
        page: p,
        id: id,
        line: line,
        ep: ep,
      );
}

/// 播放页 · Anime4K 实时超分 (GLSL 着色器管线)
///
/// media_kit 底层是 libmpv, 原生支持 mpv 的 glsl-shaders 参数:
/// 把 Anime4K 的 .glsl 着色器按顺序挂入渲染管线, 在播放端实时完成
/// 高光钳制 -> CNN 细节恢复 -> CNN 放大 -> 自适应锐化。
///
/// 着色器文件放入工程 shaders/ 目录并在 pubspec.yaml 的 assets 中声明:
///   Anime4K_Clamp_Highlights.glsl
///   Anime4K_Restore_CNN_M.glsl
///   Anime4K_Upscale_CNN_x2_M.glsl
///   Anime4K_AutoDownscalePre_x2.glsl
///   Anime4K_Upscale_CNN_x2_S.glsl
///
/// 未安装着色器时开关仍然可用但不会生效 (自动跳过, 不报错)。
class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    this.url = "",
    required this.title,
    this.cover = "",
    this.sources = const <PlaySource>[],
    this.autoDiag = false,
  });
  final String url;
  final String title;

  /// 封面: 起播前先铺这张图, 避免"点了播放先黑一片"
  final String cover;

  /// 备选片源链: 第 0 条为默认线路, 起播失败时按顺序切换
  final List<PlaySource> sources;

  /// 自检模式: 进入后自动弹出超分诊断面板 (仅 --probe-player 调试入口使用)
  final bool autoDiag;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  late final Player _player;
  late final VideoController _controller;
  bool _srOn = true;        // Anime4K 超分开关
  bool _fullscreen = false; // 横屏全屏播放
  bool _srReady = false;    // 着色器是否已就绪
  bool _srApplied = false;  // mpv 是否真的挂上着色器管线 (回读确认)

  // —— 自绘播放控件 (MI 动漫式: 轻量覆盖层, 单击显隐) ——
  final ValueNotifier<Duration> _posN = ValueNotifier(Duration.zero);
  // 弹幕层用全速进度 (进度条那条按 200ms 节流, 弹幕需要更细的时间点)
  final ValueNotifier<Duration> _posDm = ValueNotifier(Duration.zero);
  Duration _dur = Duration.zero;
  bool _playing = true;
  bool _buffering = true;
  bool _controls = true;
  bool _firstFrame = false;   // 是否已经出画 (着色器只在出画后才挂)
  String _errMsg = "";        // 起播失败提示 (替代原来的"黑屏干等")
  Timer? _hideTimer;
  int _posTick = 0;

  // —— 选集 (从 /api/anime/detail 拉线路与剧集, 播放页内直接切) ——
  List<Map<String, dynamic>> _lines = const [];
  String _curLine = "";
  String _curEp = "";

  // —— 下方信息面板 (版式对齐 B 站番剧页) ——
  int _tab = 0;                       // 0 详情 / 1 评论
  bool _epAsc = true;                 // 选集正序 / 倒序
  bool _fav = false;                  // 是否已追番
  Map<String, dynamic>? _meta;        // 详情信息 (封面/年份/地区/分类)
  List<Anime> _related = const [];    // 相关动画
  BangumiInfo? _bgm;                  // Bangumi 资料 (介绍页)
  bool _bgmLoading = false;
  List<BangumiCharacter> _chars = const []; // 角色 & 声优 (Bangumi)
  bool _charsLoading = false;
  bool _charsFailed = false;

  String get _metaTitle {
    final t = "${_meta?["title"] ?? ""}".trim();
    if (t.isNotEmpty) return t;
    final head = widget.title.split("·").first.trim();
    return head.isEmpty ? widget.title : head;
  }

  String get _metaCover {
    final c = "${_meta?["cover"] ?? ""}".trim();
    return c.isEmpty ? widget.cover : c;
  }

  // 着色器相关日志 (mpv 编译/加载失败会打到 log 流里), 用于诊断超分是否真的生效
  final List<String> _srLog = [];
  // 全部 mpv 日志 (自检模式下用于定位起播/渲染问题)
  final List<String> _allLog = [];
  StreamSubscription? _logSub;
  String _srReadback = "";

  // —— 解码器自动匹配 + 3 秒稳定性测试 ——
  String _decMode = "解码探测中";
  int _hwErrCount = 0;   // 稳定性窗口内与硬件解码相关的报错条数
  bool _decVerified = false;

  /// 用户手选的解码方式 (null = 跟随画质档位)
  DecodeMode? _decOverride;

  /// 实际生效的解码方式: 手动指定优先, 否则用当前档位的默认值
  DecodeMode get _decEff =>
      _decOverride ?? ShaderTierConfig.profileOf(_tier).decoder;

  // —— 激进内存缓存 / 预加载 ——
  String _cacheMode = "缓存探测中";

  // —— 多片源并线切换 ——
  late List<PlaySource> _sources;
  int _srcIdx = 0;
  String _srcStatus = "";
  int _switchSeq = 0;

  /// 本条线路的广告过滤结果是否已经提示过 (切线路/切集会重置)
  bool _adHintShown = false;

  /// 正在切集/切线路: 这条路径上的解码探测只做快速判断, 不拖慢起播
  bool _switching = false;

  // —— 进度记忆 (退出/切集后回到同一秒继续看) ——
  Timer? _saveTimer;
  bool _resumeDone = false;
  String _resumeTip = "";
  Timer? _resumeTipTimer;

  // —— 弹幕 (B站按番名+集数抓取, 自己发的存本机) ——
  bool _dmOn = true;
  double _dmOpacity = 1.0;
  List<DanmakuItem> _dm = const <DanmakuItem>[];
  bool _dmLoading = false;

  /// 没抓到弹幕时给一句说明, 免得用户以为功能坏了
  String _dmTip = "";

  // —— 无头 WebView 截流 (直链失效时从播放页里抓真实视频流) ——
  String? _probePage;
  Completer<String?>? _probeCompleter;
  String _probeHit = "";

  // —— 移动端 Anime4K 分档 (低端/主流/旗舰), 决定挂哪几支轻量着色器 ——
  ShaderTier _tier = ShaderTier.balanced;

  // —— 播放流畅度守护: 高分辨率片源跳过超分, 掉帧时自动降档 ——
  Timer? _perfTimer;
  int _lastDrops = 0;
  int _videoW = 0;
  int _videoH = 0;
  String _srNote = "";

  // —— 声音 / 画面细调 (对齐电脑端的立体音效、对白增强与画质细调) ——
  PlayTuning _tune = PlayTuning();
  String _afReadback = "";   // mpv 回读的 af 串: 空表示本机不支持音频滤镜
  bool _afFailed = false;

  List<String> get _shaderFiles => ShaderTierConfig.assetsOf(_tier);

  @override
  void initState() {
    super.initState();
    _player = Player();
    _controller = VideoController(_player);
    // 抓取 mpv 日志里与着色器相关的行 (编译失败/路径不存在都会在这里出现)
    _logSub = _player.stream.log.listen((log) {
      final text = log.text;
      final l = text.toLowerCase();
      _allLog.add("${log.level} ${log.prefix}: ${text.trim()}");
      if (_allLog.length > 200) _allLog.removeAt(0);
      // 关键错误同时打到 logcat (release 下 print 会被丢弃, developer.log 不会),
      // 方便用 adb logcat 排查起播/VO/着色器问题
      if ("${log.level}".toLowerCase() == "error" ||
          "${log.level}".toLowerCase() == "warn") {
        dev.log("${log.prefix}: ${text.trim()}", name: "mpv");
      }
      if (l.contains("shader") || l.contains("glsl")) {
        _srLog.add(text.trim());
        if (_srLog.length > 80) _srLog.removeAt(0);
      }
      // 硬件解码失败/回退的信号 (d3d11va / dxva2 / hwdec 相关报错)
      final hwRelated = l.contains("hwdec") ||
          l.contains("hardware") ||
          l.contains("d3d11va") ||
          l.contains("dxva2");
      if (hwRelated && (l.contains("error") || l.contains("fail"))) {
        _hwErrCount++;
      }
      // 音频滤镜没装起来 (libmpv 未编译 lavfi) 时 mpv 会报 audio filter 相关错误
      if (l.contains("audio filter") &&
          (l.contains("error") || l.contains("fail"))) {
        _afFailed = true;
      }
    });
    // 播放状态流: 驱动自绘控件 (进度条/播放键/缓冲圈)
    _player.stream.position.listen((p) {
      if (!mounted) return;
      _posDm.value = p;
      // 位置流很密: 只更新进度条 (ValueNotifier), 不再整页 setState
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - _posTick < 200) return;
      _posTick = now;
      _posN.value = p;
    });
    _player.stream.duration.listen((d) {
      if (mounted) setState(() => _dur = d);
    });
    _player.stream.playing.listen((v) {
      if (mounted) setState(() => _playing = v);
      // 暂停时立即落一次进度, 防止被杀进程丢掉这一段
      if (!v) unawaited(_persist());
    });
    _player.stream.buffering.listen((v) {
      if (mounted) setState(() => _buffering = v);
    });
    // 首帧到达: 记录并自动收起控件
    _player.stream.width.listen((w) {
      if (!mounted || _firstFrame || w == null || w <= 0) return;
      _firstFrame = true;
      if (mounted) setState(() => _errMsg = "");
      _hideLater();
    });
    _boot();
  }

  Future<void> _boot() async {
    _sources = widget.sources.isNotEmpty
        ? _cleanFirst([...widget.sources])
        : [PlaySource(label: "默认线路", url: widget.url)];
    // 读取用户上次选的着色器档位 (首次按 CPU 核数自动推断)
    _tier = await ShaderTierConfig.load();
    // 解码方式: 没手动设过就跟着画质档位走
    _decOverride = await DecodePref.loadNullable();
    // 声音 / 画面细调: 与档位一起从本地读取, 起播前就套用, 不用等用户再调一次
    _tune = await PlayTuning.load();
    if (widget.autoDiag) {
      // 自检模式: 用本地图片当测试源, 让静态图常驻显示 (默认 1 秒就结束),
      // 这样即使没有网络/视频文件也能验证着色器是否真的参与渲染
      final native = _player.platform;
      if (native is NativePlayer) {
        await native.setProperty("image-display-duration", "inf");
        await native.setProperty("loop-file", "inf");
      }
    }
    await _configureDecoder();
    await _configureCache();
    await _applyAudio();
    await _applyPicture();
    // 缩放器类参数必须在 open 之前设好: libmpv 只在加载片源时读一次
    if (Platform.isAndroid && _srOn) await _applyScaleOptions();
    await _openIndex(0);
    // 关键: 先等真正出画, 再挂钩着色器管线。
    // 旧逻辑一进播放页就挂 Anime4K, 只要着色器与手机 GPU / mpv 渲染后端不兼容,
    // mpv 会渲染失败 —— 表现就是"点了播放一片黑"。出画后再挂, 挂失败也只丢画质不丢画面。
    await _awaitFirstFrame();
    await _initSuperRes();
    // 8 秒巡检一次掉帧: 真掉帧先关超分, 还掉就降档, 保证观感优先
    _perfTimer = Timer.periodic(const Duration(seconds: 8), (_) => _checkPerf());
    unawaited(_loadLines());
    // 续播与弹幕都不依赖选集列表: 直接跑, 选集接口慢/失败也不影响
    unawaited(_restoreProgress());
    unawaited(_loadDm());
    unawaited(_touchHistory());
    unawaited(_loadFav());
    unawaited(_loadRelated());
    // 每 8 秒刷一次进度: 记在本机, 下次进来直接续播
    _saveTimer = Timer.periodic(const Duration(seconds: 8), (_) => _persist());
  }

  /// 等首帧出画 (最多 12 秒); 超时先退回软件解码再给 4 秒, 仍无画面就显示错误卡片,
  /// 而不是让用户对着一块黑屏猜。
  Future<void> _awaitFirstFrame() async {
    for (var i = 0; i < 24; i++) {
      if (!mounted) return;
      if (_player.state.width != null && _player.state.width! > 0) {
        _firstFrame = true;
        if (mounted) setState(() => _errMsg = "");
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    final native = _player.platform;
    if (native is NativePlayer) {
      // 硬件解码器与片源不兼容时最常见的表现就是黑屏, 退回软件解码再试
      await native.setProperty("hwdec", "no");
      _decMode = "软件解码(兜底)";
      if (mounted) setState(() {});
      await Future<void>.delayed(const Duration(seconds: 4));
      if (_player.state.width != null) {
        _firstFrame = true;
        if (mounted) setState(() => _errMsg = "");
        return;
      }
    }
    if (mounted) {
      setState(() => _errMsg = "画面出不来: 片源可能已失效, 或本机解码器不支持该编码");
    }
  }

  /// 拉当前番剧的线路/剧集, 用于播放页内的「选集」
  Future<void> _loadLines() async {
    if (_sources.isEmpty) return;
    final id = _sources[_srcIdx].id;
    if (id.isEmpty) return;
    try {
      final d = await ApiClient.I.data("/api/anime/detail", {"id": id})
          as Map<String, dynamic>;
      final lines = ((d["lines"] as List?) ?? [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .where((e) => ((e["episodes"] as List?) ?? []).isNotEmpty)
          .toList();
      if (!mounted || lines.isEmpty) return;
      setState(() {
        _meta = d;
        _lines = lines;
        _renumberLines();
        _curLine = _sources[_srcIdx].line;
        _curEp = _sources[_srcIdx].ep;
        if (_curLine.isEmpty) _curLine = "${lines.first["line"]}";
        if (_curEp.isEmpty) {
          final eps = (lines.first["episodes"] as List).whereType<Map>();
          if (eps.isNotEmpty) _curEp = "${eps.first["ep"]}";
        }
      });
      unawaited(_loadAggLines(id, "${d["title"] ?? ""}"));
      unawaited(_loadBgm());
    } catch (_) {
      // 选集只是增强功能, 拉不到不影响播放
    }
  }

  // ---------------------------------------------------------------------------
  // 进度记忆 / 观看历史 / 弹幕
  // ---------------------------------------------------------------------------

  /// 当前片源对应的集名 (选集里查不到就用「第N集」或标题尾段)
  String _epNameOf(PlaySource s) {
    final n = _epName(s.line, s.ep);
    if (n.isNotEmpty && !n.startsWith("第")) return n;
    final tail = widget.title.split("·");
    if (tail.length > 1 && tail.last.trim().isNotEmpty) return tail.last.trim();
    return n;
  }

  /// 刚点开就先记一条历史 (哪怕只看了几秒, 历史里也能点回来)
  Future<void> _touchHistory() async {
    if (_sources.isEmpty) return;
    final s = _sources[_srcIdx];
    if (s.id.isEmpty || s.line.isEmpty || s.ep.isEmpty) return;
    await WatchProgress.touchHistory(
      id: s.id,
      line: s.line,
      ep: s.ep,
      title: _metaTitle,
      cover: _metaCover,
      epName: _epNameOf(s),
    );
  }

  /// 落盘当前进度: 每 8 秒 / 暂停 / 切集 / 退出各一次
  Future<void> _persist() async {
    if (_sources.isEmpty) return;
    final s = _sources[_srcIdx];
    if (s.id.isEmpty || s.line.isEmpty || s.ep.isEmpty) return;
    final pos = _posN.value.inSeconds;
    // 分片流刚起播时时长可能偏小, 用已播秒数兜底, 避免写出 pos > dur 的怪记录
    final dur = _dur.inSeconds < pos ? pos : _dur.inSeconds;
    if (dur <= 0 || pos <= 5) return;
    await WatchProgress.save(
      id: s.id,
      line: s.line,
      ep: s.ep,
      title: _metaTitle,
      cover: _metaCover,
      epName: _epNameOf(s),
      pos: pos,
      dur: dur,
    );
  }

  /// 进入 / 切集后自动续播: 读到这一集上次的秒数, 出画后 seek 过去
  Future<void> _restoreProgress() async {
    if (_resumeDone || _sources.isEmpty) return;
    final s = _sources[_srcIdx];
    _resumeDone = true; // 每集只尝试一次
    if (s.id.isEmpty || s.line.isEmpty || s.ep.isEmpty) return;
    final row = await WatchProgress.of(s.id, s.line, s.ep);
    final pos = (row?["pos"] as num?)?.toInt() ?? 0;
    final savedDur = (row?["dur"] as num?)?.toInt() ?? 0;
    if (row == null || pos < 10) return;
    // 等时长探测出来再 seek: HLS 刚起播时 duration 可能只是首个分片 (十几秒),
    // 直接拿它判断"已看完"会把续播跳过, 所以等到分钟级再动手。
    for (var i = 0; i < 40; i++) {
      if (!mounted) return;
      if (_dur.inSeconds >= 30) break;
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    if (!mounted) return;
    final total = _dur.inSeconds >= 30 ? _dur.inSeconds : savedDur;
    // 只有确实接近片尾才判定"看完了"; 时长未知/偏小时照常续播
    if (total >= 60 && pos >= total - 8) return;
    await _player.seek(Duration(seconds: pos));
    _showResumeTip("已续播至 ${WatchProgress.fmt(pos)}");
  }

  void _showResumeTip(String text) {
    _resumeTipTimer?.cancel();
    if (!mounted) return;
    setState(() => _resumeTip = text);
    _resumeTipTimer = Timer(const Duration(seconds: 6), () {
      if (mounted) setState(() => _resumeTip = "");
    });
  }

  /// 拉这一集弹幕: 本机自己的先显示, B站的结果到了再合并
  Future<void> _loadDm() async {
    if (_sources.isEmpty) return;
    final s = _sources[_srcIdx];
    if (s.ep.isEmpty) return;
    final local = await Danmaku.localOf("${s.id}|${s.ep}");
    if (!mounted) return;
    setState(() {
      _dm = local;
      _dmLoading = true;
    });
    final remote = await Danmaku.load(_metaTitle, s.ep);
    if (!mounted) return;
    final all = <DanmakuItem>[...remote, ...local]
      ..sort((a, b) => a.t.compareTo(b.t));
    setState(() {
      _dm = all;
      _dmLoading = false;
      _dmTip = all.isEmpty ? "本番 B 站未收录 · 暂无弹幕" : "";
    });
    if (all.isEmpty) {
      Future.delayed(const Duration(seconds: 6), () {
        if (mounted && _dm.isEmpty) setState(() => _dmTip = "");
      });
    }
  }

  /// 发弹幕: 落在当前播放时间点, 同时存本机 (下次进同一集还能看到)
  Future<void> _sendDanmaku() async {
    if (_sources.isEmpty) return;
    final ctrl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("发一条弹幕",
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 50,
          decoration: const InputDecoration(
            hintText: "说点什么…",
            counterText: "",
          ),
          onSubmitted: (v) => Navigator.of(ctx).pop(v),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(), child: const Text("取消")),
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(ctrl.text),
              child: const Text("发送")),
        ],
      ),
    );
    final t = (text ?? "").trim();
    ctrl.dispose();
    if (t.isEmpty || !mounted || _sources.isEmpty) return;
    final s = _sources[_srcIdx];
    final item = DanmakuItem(
      t: _posN.value.inMilliseconds / 1000.0,
      text: t,
    );
    await Danmaku.addLocal("${s.id}|${s.ep}", item);
    if (!mounted) return;
    setState(() {
      _dm = [..._dm, item]..sort((a, b) => a.t.compareTo(b.t));
      _dmOn = true;
    });
    showHint(context, "弹幕已发送");
  }

  /// 跨片源聚合线路: 同上名片在其它站点上的线路也列进来 (后台补, 不拖慢选集弹层)
  Future<void> _loadAggLines(String id, String title) async {
    try {
      final agg = await ApiClient.I.data("/api/anime/agg_lines", {
        "id": id,
        "title": title.isEmpty ? widget.title : title,
      });
      final extra = ((agg is Map ? agg["lines"] : null) as List?) ?? const [];
      if (!mounted || extra.isEmpty) return;
      setState(() {
        final merged = [
          ..._lines,
          ...extra.whereType<Map>().map((e) => Map<String, dynamic>.from(e)),
        ];
        // 无贴片广告的站排前面 (稳定排序: 同渠道保持原线路顺序)
        final keyed = [
          for (var i = 0; i < merged.length; i++) (i, merged[i])
        ];
        keyed.sort((a, b) {
          final ra = MobileVod.cleanRank(_chOf(a.$2));
          final rb = MobileVod.cleanRank(_chOf(b.$2));
          return ra != rb ? ra.compareTo(rb) : a.$1.compareTo(b.$1);
        });
        _lines = [for (final e in keyed) e.$2];
        _renumberLines();
      });
    } catch (_) {
      // 聚合失败就只用本片源的线路
    }
  }

  /// 线路所属渠道: 优先 channel 字段, 老数据从 "x0@3" 尾巴取
  static int _chOf(Map<String, dynamic> l) {
    final v = l["channel"];
    if (v is int) return v;
    return int.tryParse("${l["line"] ?? ""}".split("@").last) ?? 99;
  }

  /// 播放页内再排一次: 无论上游怎么传, 默认播的第 0 条一定是最干净的渠道
  List<PlaySource> _cleanFirst(List<PlaySource> list) {
    final keyed = [for (var i = 0; i < list.length; i++) (i, list[i])];
    keyed.sort((a, b) {
      final r = MobileVod.cleanRank(_chOfSource(a.$2))
          .compareTo(MobileVod.cleanRank(_chOfSource(b.$2)));
      return r != 0 ? r : a.$1.compareTo(b.$1);
    });
    return [for (final e in keyed) e.$2];
  }

  /// 片源属于哪个渠道: id 形如 "c0:12345", 老数据从 "x0@3" 取尾巴
  static int _chOfSource(PlaySource s) {
    final m = RegExp(r"^c(\d+):").firstMatch(s.id);
    if (m != null) return int.parse(m.group(1)!);
    return int.tryParse(s.line.split("@").last) ?? 99;
  }

  /// 线路统一编号: 次元1、次元2… (多站聚合后也连续, 不会出现两个「次元1」)
  void _renumberLines() {
    for (var k = 0; k < _lines.length; k++) {
      final ch = _chOf(_lines[k]);
      // 直接在线路名上标出来, 用户一眼能选到没有贴片广告的那条
      final tag = MobileVod.hasKnownAds(ch) ? " · 含广告" : " · 无广告";
      _lines[k]["name"] = "次元${k + 1}$tag";
    }
  }

  /// 播放页内切集 / 切线路
  Future<void> _switchEp(String line, String ep) async {
    if (_sources.isEmpty) return;
    await _persist(); // 先把旧集看到哪儿存下来
    final id = _sources[_srcIdx].id;
    final name = _epName(line, ep);
    setState(() {
      _curLine = line;
      _curEp = ep;
      _errMsg = "";
      _firstFrame = false;
      _srcStatus = "切换 $name…";
      _resumeDone = false;
      _resumeTip = "";
      _dm = const <DanmakuItem>[];
    });
    _sources = [PlaySource(label: name, id: id, line: line, ep: ep)];
    _srcIdx = 0;
    _switching = true;
    await _openIndex(0);
    await _awaitFirstFrame();
    _switching = false;
    if (_srOn && _srReady) await _applyAnime4K();
    unawaited(_touchHistory());
    unawaited(_restoreProgress());
    unawaited(_loadDm());
  }

  String _epName(String line, String ep) {
    for (final l in _lines) {
      if ("${l["line"]}" != line) continue;
      for (final e in ((l["episodes"] as List?) ?? []).whereType<Map>()) {
        if ("${e["ep"]}" == ep) return "${e["name"] ?? ep}";
      }
    }
    return "第$ep集";
  }

  /// 给 mpv 补浏览器 UA + 同源 Referer
  ///
  /// 移动端不再经过电脑端代理, libmpv 默认 UA 是 "libmpv", 绝大多数片源 CDN
  /// 会直接 403 或返回空分片 (表现为一直黑屏、日志里 "no frame!")。
  static const _kBrowserUA =
      "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36";

  Future<void> _applyHttpHeaders(String url) async {
    final native = _player.platform;
    if (native is! NativePlayer) return;
    final u = Uri.tryParse(url);
    final origin = (u == null || u.host.isEmpty) ? "" : "${u.scheme}://${u.host}/";
    await native.setProperty("user-agent", _kBrowserUA);
    await native.setProperty(
        "http-header-fields", origin.isEmpty ? "" : "Referer: $origin");
    await native.setProperty("network-timeout", "20");
  }

  /// 解析并播放第 i 条片源 (直链缺失时现场请求后端解析)
  Future<void> _openIndex(int i) async {
    if (i >= _sources.length) {
      // 没有更多片源了: 保留当前这条继续缓冲, 不谎报"全部不可用"
      if (mounted) {
        setState(() =>
            _srcStatus = "${_sources[_srcIdx].label} · 缓冲中(无更多片源)");
      }
      return;
    }
    _srcIdx = i;
    _decVerified = false;
    _decMode = "解码探测中";
    final s = _sources[i];
    // 播放时已静默预缓存到本机的集: 直接播本地文件, 秒开且不耗流量
    final local = DownloadManager.I.localFileOf(widget.title, s.label);
    if (local != null && local.isNotEmpty) {
      try {
        await _player.open(Media(local));
        if (mounted) setState(() => _srcStatus = "${s.label} · 本地缓存");
        unawaited(_verifyDecoder(quick: true));
        unawaited(_prefetchNext(2));
        return;
      } catch (_) {
        // 本地文件损坏就照常走网络
      }
    }
    if (mounted) setState(() => _srcStatus = "连接 ${s.label}…");
    _adHintShown = false;

    try {
      var src = s;
      if (src.url.isEmpty) {
        final r = await ApiClient.I.data("/api/anime/play", {
          "id": src.id,
          "line": src.line,
          "ep": src.ep,
        }) as Map<String, dynamic>;
        final u = "${r["url"] ?? ""}";
        if (u.isEmpty) throw Exception("未取到播放地址");
        src = src.resolved(u, "${r["page"] ?? ""}");
        _sources[i] = src;
      }
      if (!mounted) return;
      await _applyHttpHeaders(src.url);
      // m3u8 走本地回环代理, 剔掉贴片广告块后再交给播放器
      final playUrl = await HlsAdFilter.I.wrap(src.url);
      await _player.open(Media(playUrl));
      unawaited(_verifyDecoder(quick: _switching));
      if (mounted) setState(() => _srcStatus = src.label);
      unawaited(_noteAdSkip());
      // 边播边把后面 2 集静默缓存到本机, 切集时直接读本地文件
      unawaited(_prefetchNext(2));
    } catch (e) {
      unawaited(_failover("解析失败: $e", i));
    }
  }

  /// 起播看门狗已由 _awaitFirstFrame 接管:
  /// 旧实现会在 12 秒后自动切源, 用户看到的是"自己跳走了/黑着不动";
  /// 现在改为软件解码兜底 + 明确的错误卡片, 由用户决定重试还是换源。

  /// 起播后回填广告过滤结果 (清单由播放器异步拉取, 轮询等统计出现)
  ///
  /// 三种结果都给提示, 对齐电脑端: 剔除成功报秒数, 本来没有广告就明说,
  /// 直链 (非 m3u8) 无法过滤也如实告知, 不再"什么都不说"。
  Future<void> _noteAdSkip() async {
    final src = _sources.isNotEmpty ? _sources[_srcIdx] : null;
    final label = src?.label ?? "当前线路";
    final hls = src == null || HlsAdFilter.looksLikeHls(src.url);
    if (hls) {
      for (var i = 0; i < 16 && HlsAdFilter.lastRemovedBlocks <= 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (!mounted) return;
      }
    }
    if (!mounted) return;
    final blocks = HlsAdFilter.lastRemovedBlocks;
    final secs = HlsAdFilter.lastRemovedSeconds;
    final msg = !hls
        ? "$label · 直连播放, 无广告过滤"
        : blocks > 0
            ? "$label · 已剔除 ${secs.toStringAsFixed(0)}s 贴片广告"
            : "$label · 本条线路无贴片广告";
    setState(() => _srcStatus = msg);
    if (!_adHintShown) {
      _adHintShown = true;
      showHint(context, msg);
    }
  }

  /// 起播后静默预缓存当前集之后的 [count] 集 (默认 2 集)
  ///
  /// 只入队, 不打断播放: 走 DownloadManager 的串行队列, 任务标记 silent,
  /// 不会出现在「下载」页; 切集时 _openIndex 会发现本地文件直接播放。
  Future<void> _prefetchNext(int count) async {
    if (_lines.isEmpty || _curEp.isEmpty) return;
    final eps = _episodesOf(_curLine);
    if (eps.isEmpty) return;
    var idx = eps.indexWhere((e) => "${e["ep"]}" == _curEp);
    if (idx < 0) idx = 0;
    final id = _sources.isNotEmpty ? _sources[_srcIdx].id : "";
    final title = widget.title;
    final jobs = <Future<void>>[];
    for (var k = 1; k <= count; k++) {
      final pos = idx + k;
      if (pos >= eps.length) break;
      final e = eps[pos];
      final ep = "${e["ep"]}";
      if (ep.isEmpty) continue;
      final name = _epName(_curLine, ep);
      if (DownloadManager.I.localFileOf(title, name) != null) continue;
      final known = "${e["url"] ?? ""}";
      jobs.add(() async {
        try {
          final u = known.isNotEmpty
              ? known
              : "${(await ApiClient.I.data("/api/anime/play", {
                  "id": id,
                  "line": _curLine,
                  "ep": ep,
                }) as Map<String, dynamic>)["url"] ?? ""}";
          if (u.isEmpty) return;
          await DownloadManager.I.enqueue(
            url: u,
            title: title,
            ep: name,
            cover: _metaCover,
            silent: true,
          );
        } catch (_) {}
      }());
    }
    if (jobs.isEmpty) return;
    await Future.wait(jobs);
    await DownloadManager.I.trimPrefetch();
  }

  /// 片源失效处理: 先用无头 WebView 从播放页截真实流, 失败再换下一条线路
  Future<void> _failover(String why, int i) async {
    if (!mounted || i != _srcIdx) return;
    final seq = ++_switchSeq;
    final s = _sources[i];

    if (s.page.isNotEmpty) {
      setState(() => _srcStatus = "无头截流中…");
      final u = await _probeStream(s.page);
      if (!mounted || seq != _switchSeq) return;
      if (u != null) {
        _sources[i] = s.resolved(u, s.page);
        await _applyHttpHeaders(u);
        await _player.open(Media(await HlsAdFilter.I.wrap(u)));
        unawaited(_verifyDecoder());
        if (mounted) setState(() => _srcStatus = "${s.label} · 截流");
        return;
      }
    }

    if (!mounted || seq != _switchSeq) return;
    setState(() => _srcStatus = "切换片源 ($why)");
    await _openIndex(i + 1);
  }

  /// 用 1×1 的不可见 WebView 打开播放页, 从网络层截获真实 m3u8/mp4 地址
  Future<String?> _probeStream(String page) async {
    final c = Completer<String?>();
    _probeCompleter = c;
    _probeHit = "";
    setState(() => _probePage = page);
    final timer = Timer(const Duration(seconds: 12), () {
      if (!c.isCompleted) c.complete(null);
    });
    final u = await c.future;
    timer.cancel();
    _probeCompleter = null;
    if (mounted) setState(() => _probePage = null);
    return u;
  }

  void _onProbeResource(String raw) {
    final u = raw.trim();
    if (u.isEmpty) return;
    final lu = u.toLowerCase();
    if (!lu.contains(".m3u8") && !lu.contains(".mp4")) return;
    _probeHit = u;
    final c = _probeCompleter;
    if (c != null && !c.isCompleted) c.complete(u);
  }

  Widget _buildProbe(String page) => Offstage(
        child: SizedBox(
          width: 1,
          height: 1,
          child: InAppWebView(
            initialUrlRequest: URLRequest(url: WebUri(page)),
            initialSettings: InAppWebViewSettings(
              javaScriptEnabled: true,
              mediaPlaybackRequiresUserGesture: false,
            ),
            shouldInterceptRequest: (ctrl, req) async {
              _onProbeResource(req.url?.toString() ?? "");
              return null;
            },
            onLoadResource: (ctrl, res) =>
                _onProbeResource(res.url?.toString() ?? ""),
          ),
        ),
      );

  /// 是否为移动/计量网络 (蜂窝/WWAN)
  /// 桌面 Windows 没有公开的"计量网络"查询接口, 这里用网卡名做保守判断:
  /// 只要存在疑似蜂窝网卡, 就按省流量策略处理, 宁可不预加载也不偷跑流量。
  Future<bool> _isMobileNetwork() async {
    try {
      final list = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      for (final ni in list) {
        final n = ni.name.toLowerCase();
        if (n.contains("wwan") ||
            n.contains("cellular") ||
            n.contains("蜂窝") ||
            n.contains("mobile")) {
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  /// 内存缓存 + 预加载 (手机内存有限, 缓冲也要收敛)
  ///
  /// 非移动网络下预读一段时间, 拖动进度条不必回源:
  ///   demuxer-max-bytes       前向缓冲上限 (256 MiB, 兼顾内存与卡顿)
  ///   demuxer-max-back-bytes  向后回看缓冲 (64 MiB)
  ///   demuxer-readahead-secs  预读时长 (60 秒, 再多只占内存不提升流畅度)
  ///   stream-buffer-size      单次网络读取块 (2 MiB, 减少 HTTP 往返)
  /// 移动网络下收敛为最小缓冲, 避免偷偷跑流量。
  Future<void> _configureCache() async {
    final native = _player.platform;
    if (native is! NativePlayer) return;

    // 丢帧保同步: 解码跟不上时宁可丢帧也不要音画漂移/整体卡住
    await native.setProperty("framedrop", "vo");

    if (await _isMobileNetwork()) {
      await native.setProperty("demuxer-max-bytes", "24MiB");
      await native.setProperty("demuxer-max-back-bytes", "8MiB");
      await native.setProperty("demuxer-readahead-secs", "8");
      _cacheMode = "省流量";
      return;
    }

    // 缓冲跟着画质档位走: 入门机少占内存, 旗舰机多预读, 拖进度条更顺
    final p = ShaderTierConfig.profileOf(_tier);
    await native.setProperty("demuxer-max-bytes", "${p.cacheMiB}MiB");
    await native.setProperty(
        "demuxer-max-back-bytes", "${(p.cacheMiB / 3).round()}MiB");
    await native.setProperty("demuxer-readahead-secs", "${p.readaheadSec}");
    await native.setProperty("stream-buffer-size", "2MiB");
    _cacheMode = "预加载 ${p.cacheMiB}M";
  }

  /// 套用声音细调: af 滤镜链 (立体音效 / 对白增强) + 音量 (最高 200%)
  ///
  /// 参数与电脑端 Web Audio 版本一致, 只是改用 libmpv 的 lavfi 滤镜实现;
  /// 若本机 libmpv 未编译音频滤镜, mpv 会拒绝这条 af, 回读为空 → 界面提示不支持。
  Future<void> _applyAudio() async {
    final native = _player.platform;
    if (native is! NativePlayer) return;
    try {
      await native.setProperty("volume-max", "200");
      await native.setProperty("volume", "${_tune.volume}");
      await native.setProperty("af", _tune.audioFilter);
      _afReadback = (await native.getProperty("af")).trim();
      _afFailed = _tune.audioFilter.isNotEmpty && _afReadback.isEmpty;
      // 滤镜链没被接受时立刻清空 af, 让音频回到直通, 避免整集没声音
      if (_afFailed) {
        try {
          await native.setProperty("af", "");
        } catch (_) {}
      }
    } catch (_) {
      _afFailed = _tune.audioFilter.isNotEmpty;
    }
    if (mounted) setState(() {});
  }

  /// 套用画面细调: 亮度/对比度/饱和度/伽马/色调/锐度
  ///
  /// 这些都是 mpv 的 VO 级属性, 直接作用在渲染阶段的 GPU 上,
  /// 不额外插滤镜, 不影响硬解零拷贝, 改完当帧生效。
  Future<void> _applyPicture() async {
    final native = _player.platform;
    if (native is! NativePlayer) return;
    final props = <String, double>{
      "brightness": _tune.brightness,
      "contrast": _tune.contrast,
      "saturation": _tune.saturation,
      "gamma": _tune.gamma,
      "hue": _tune.hue,
      "sharpen": _tune.sharpen,
    };
    for (final e in props.entries) {
      try {
        await native.setProperty(e.key, e.value.toStringAsFixed(2));
      } catch (_) {
        // 个别属性在旧版 libmpv 上不存在, 跳过即可
      }
    }
  }

  /// 可用的硬件解码器候选 (移动端主要走 MediaCodec)
  ///
  /// Android: mediacodec (零拷贝, 直接把解码帧交给 GPU) → mediacodec-copy
  /// (解不出来时回退到 CPU 拷贝模式, 兼容性更好) → auto-safe → 纯软解。
  List<String> get _hwdecCandidates {
    if (Platform.isAndroid) {
      return ["mediacodec", "mediacodec-copy", "auto-safe", "no"];
    }
    if (Platform.isIOS) {
      return ["videotoolbox", "auto-safe"];
    }
    if (Platform.isWindows) {
      return ["auto-safe", "d3d11va", "dxva2", "nvdec", "auto-copy-safe"];
    }
    if (Platform.isMacOS) {
      return ["auto-safe", "videotoolbox"];
    }
    if (Platform.isLinux) {
      return ["auto-safe", "vaapi", "vdpau", "nvdec", "vulkan"];
    }
    return ["auto-safe"];
  }

  /// 解码器自动匹配 + 解码/渲染分线程
  ///
  /// - 先用 `auto-safe` 起播 (mpv 自己枚举本机可用的硬件解码器);
  /// - `vd-queue-enable=yes` + `vd-queue-max-secs`: 解码线程与渲染线程之间
  ///   插入帧队列, 解码不再阻塞 VO 的渲染节奏;
  /// - `vd-lavc-threads=N`: 软件解码时用独立线程池并行解码 (硬解时该参数无效)。
  Future<void> _configureDecoder() async {
    final native = _player.platform;
    if (native is! NativePlayer) return;
    await native.setProperty("hwdec", _hwdecProp);
    final threads = (Platform.numberOfProcessors - 1).clamp(2, 16);
    await native.setProperty("vd-lavc-threads", "$threads");
    await native.setProperty("vd-queue-enable", "yes");
    await native.setProperty("vd-queue-max-secs", "3");
    // 直接渲染: 解码帧尽量留在显存里, 少一次 CPU 拷贝 (硬解/软解都受益)
    await native.setProperty("vd-lavc-dr", "yes");
    // 动漫片源不需要反交错, 关掉可省一层处理
    await native.setProperty("deinterlace", "no");
    // 手机常见的 HEVC / AV1 / VP9 都在 libmpv 的 ffmpeg 解码表里;
    // 打开硬解优先列表, 系统解不了的编码自动落回软解, 不再整集黑屏
    if (Platform.isAndroid) {
      await native.setProperty(
          "hwdec-codecs",
          "h264,hevc,av1,vp9,vp8,mpeg4,mpeg2video,vc1");
      // 硬解多留几帧, 弱机型上减少花屏/掉帧
      await native.setProperty("hwdec-extra-frames", "12");
    }
  }

  /// 当前生效的解码方式 → mpv 的 hwdec 值
  String get _hwdecProp {
    final m = _decEff;
    if (m == DecodeMode.software) return "no";
    // 兼容模式: 解出来的帧先拷到内存再上屏, 慢一点但花屏/绿屏机型能正常出画
    if (m == DecodeMode.hardwareCopy) {
      return Platform.isAndroid ? "mediacodec-copy" : "auto-copy-safe";
    }
    if (m == DecodeMode.hardware) {
      // 跟随档位时用 auto-safe: 硬解优先, 遇到本机不支持的编码 (如 AV1)
      // 自动回落软解, 不会直接黑屏; 手动指定硬解时才强制 mediacodec
      if (!Platform.isAndroid) return "auto-safe";
      return _decOverride == null ? "auto-safe" : "mediacodec";
    }
    return "auto-safe";
  }

  /// 解码器探测链: 对每个候选硬件解码器做 3 秒稳定性测试,
  /// 失败 (回读为空 / 回落成 no / 有相关报错) 就换下一个, 全部失败才用软件解码。
  Future<void> _verifyDecoder({bool quick = false}) async {
    final native = _player.platform;
    if (native is! NativePlayer) return;

    // 软解 / 硬解是用户手选的: 不再逐个探测, 免得切集时在用户面前反复试 3 秒
    if (_decEff == DecodeMode.software) {
      await native.setProperty("hwdec", "no");
      _decMode = "软件解码";
      _decVerified = true;
      if (mounted) setState(() {});
      return;
    }
    if (_decEff == DecodeMode.hardware ||
        _decEff == DecodeMode.hardwareCopy) {
      await native.setProperty("hwdec", _hwdecProp);
      _decMode = _decEff == DecodeMode.hardwareCopy ? "硬件解码(兼容)" : "硬件解码";
      _decVerified = true;
      if (mounted) setState(() {});
      return;
    }

    for (final cand in _hwdecCandidates) {
      _hwErrCount = 0;
      _decMode = "探测 $cand";
      if (mounted) setState(() {});
      await native.setProperty("hwdec", cand);

      // 切集/切线路时只等 1.2 秒: 探测太久用户会觉得"点了没反应"
      await Future<void>.delayed(
          Duration(milliseconds: quick ? 1200 : 3000));
      if (!mounted) return;

      var cur = (await native.getProperty("hwdec-current")).trim();
      if (cur.isEmpty) {
        await Future<void>.delayed(
            Duration(milliseconds: quick ? 600 : 2000));
        if (!mounted) return;
        cur = (await native.getProperty("hwdec-current")).trim();
      }

      final ok = cur.isNotEmpty && cur != "no" && _hwErrCount == 0;
      if (ok) {
        _decMode = "硬件解码 $cur";
        _decVerified = true;
        if (mounted) setState(() {});
        return;
      }
      if (quick) break; // 首选项没成, 直接让 mpv 自己回退
    }

    await native.setProperty("hwdec", quick ? "auto-safe" : "no");
    _decMode = quick ? "硬件解码(自动回退)" : "软件解码";
    _decVerified = true;
    if (mounted) setState(() {});
  }

  Future<void> _initSuperRes() async {
    // Android 走 mpv 原生缩放/锐化管线, 不依赖 GLSL 资源;
    // 桌面端才需要探测 Anime4K 着色器是否随包
    if (Platform.isAndroid) {
      _srReady = true;
    } else {
      try {
        await rootBundle.load(_shaderFiles.first);
        _srReady = true;
      } catch (_) {
        _srReady = false;
      }
    }
    // 1080P 片源再超分只是白烧 GPU (放大两倍又缩回去), 自动跳过; 仍可手动打开
    if (_srReady) await _autoSkipSrOnSharpSource();
    if (_srReady && _srOn) await _applyAnime4K();
    if (mounted) setState(() {});
    if (widget.autoDiag) {
      // 留时间给视频起播与着色器编译, 再把诊断落盘并弹出面板
      await Future<void>.delayed(const Duration(seconds: 12));
      if (!mounted) return;
      await _dumpDiag();
      await _showDiag();
    }
  }

  /// 高分辨率片源自动跳过超分: 1080P 再放大两倍又缩回去只是白烧 GPU
  Future<void> _autoSkipSrOnSharpSource() async {
    // Android 现在是缩放器 + 锐化: 1080P 也吃得到锐化, 不再自动跳过
    if (Platform.isAndroid) return;
    final native = _player.platform;
    if (native is! NativePlayer) return;
    try {
      _videoW = int.tryParse((await native.getProperty("video-params/w")).trim()) ??
          int.tryParse((await native.getProperty("width")).trim()) ??
          0;
      _videoH = int.tryParse((await native.getProperty("video-params/h")).trim()) ??
          int.tryParse((await native.getProperty("height")).trim()) ??
          0;
      final sharp = _videoH >= 900 || (_videoH == 0 && _videoW >= 1600);
      if (sharp && _srOn) {
        _srOn = false;
        _srNote = "片源 ${_videoH > 0 ? _videoH : _videoW}P，已自动跳过超分";
        await _clearShaders();
      }
    } catch (_) {}
  }

  /// 掉帧巡检: 8 秒内 VO / 解码丢帧太多就先关超分, 再不行降为流畅档
  Future<void> _checkPerf() async {
    if (!_firstFrame) return;
    final native = _player.platform;
    if (native is! NativePlayer) return;
    var drops = 0;
    for (final k in const [
      "vo-drop-frame-count",
      "decoder-frame-drop-count",
      "frame-drop-count",
    ]) {
      try {
        final v = int.tryParse((await native.getProperty(k)).trim()) ?? 0;
        if (v > drops) drops = v;
      } catch (_) {}
    }
    final delta = drops - _lastDrops;
    _lastDrops = drops;
    if (delta < 15) return;
    // Android 只剩缩放/锐化, 先降档而不是直接关掉 (关掉等于画面一下子变糊)
    if (Platform.isAndroid && _srOn && _tier != ShaderTier.lite) {
      setState(() {
        _tier = ShaderTier.lite;
        _srNote = "掉帧，画质档已降为流畅";
      });
      await ShaderTierConfig.save(_tier);
      await _applyAnime4K();
      await _configureCache();
      await _configureDecoder();
      if (mounted) showHint(context, "已切换为流畅档，减少掉帧");
      return;
    }
    if (_srOn && _srApplied) {
      setState(() {
        _srOn = false;
        _srNote = "检测到掉帧，已自动关闭超分";
      });
      await _clearShaders();
      if (mounted) showHint(context, "播放掉帧，已自动关闭超分");
      return;
    }
  }

  /// 把 Flutter asset 里的着色器落到应用私有目录, 返回真实磁盘路径。
  ///
  /// Android 的 assets 打包在 APK 内部, libmpv 无法直接读取, 必须先解压成文件;
  /// 这里做一次尺寸比对, 文件已存在且完整就直接复用, 避免每次起播都重写。
  static Future<String> _shaderToDisk(String assetKey) async {
    final dir = await AppPaths.dataDir();
    final shaderDir = Directory("${dir.path}${Platform.pathSeparator}shaders");
    if (!shaderDir.existsSync()) shaderDir.createSync(recursive: true);

    final name = assetKey.split("/").last;
    final file = File("${shaderDir.path}${Platform.pathSeparator}$name");
    final bytes = (await rootBundle.load(assetKey)).buffer.asUint8List();
    if (!file.existsSync() || file.lengthSync() != bytes.length) {
      await file.writeAsBytes(bytes, flush: true);
    }
    return file.path;
  }

  /// 开启超分: Android 用 mpv 原生高质量缩放 + 锐化, 桌面端挂 Anime4K GLSL
  ///
  /// Anime4K 的 GLSL 依赖桌面 GL 特性 (textureGather 等), 手机 GLES 上编译不过,
  /// 表现就是"开关点了没反应"。这里改走 mpv 自带的 EWA Lanczos + 锐化 + 去色带,
  /// 同样是实时放大增强, 但任何安卓 GPU 都能跑, 且改完当帧生效。
  Future<void> _applyAnime4K() async {
    final native = _player.platform;
    if (native is! NativePlayer) return;
    if (Platform.isAndroid) {
      await _applyNativeSharpen();
      return;
    }
    // 逐个解压到私有目录, 再拼成 mpv 的着色器链
    // Android 上分隔符是 ':' (Windows 才是 ';'), 路径统一正斜杠
    final paths = <String>[];
    for (final k in _shaderFiles) {
      try {
        paths.add((await _shaderToDisk(k)).replaceAll("\\", "/"));
      } catch (_) {
        // 单个着色器缺失不影响其它, 跳过
      }
    }
    await native.setProperty("glsl-shaders", paths.join(":"));
    // 回读确认 mpv 真的挂上了管线 (失败时会返回空串)
    final applied = await native.getProperty("glsl-shaders");
    _srReadback = applied.trim();
    _srApplied = _srReadback.isNotEmpty;
  }

  /// Android 的超分管线: 缩放器与锐化强度都由画质档位决定
  Future<void> _applyNativeSharpen() async {
    final native = _player.platform;
    if (native is! NativePlayer) return;
    final p = ShaderTierConfig.profileOf(_tier);
    try {
      await _applyScaleOptions();
      // 锐化走 vf 滤镜链: --sharpen 是 vo_gpu 的后处理项, 部分安卓机型上
      // 只在起播时读一次, 运行中改它看不到效果; unsharp 是真正的滤镜,
      // 设置后立即重建滤镜链, 任何安卓 GPU 都能看出区别。
      final amt = double.tryParse(p.sharpen) ?? 0;
      final cha = (amt * 0.3).toStringAsFixed(2);
      final vf = amt <= 0
          ? ""
          : "lavfi=[unsharp=5:5:${amt.toStringAsFixed(2)}:5:5:$cha]";
      await native.setProperty("vf", vf);
      var back = (await native.getProperty("vf")).trim();
      // 个别机型/libmpv 未编译 lavfi 时会拒绝该滤镜链: 立刻清空回直通,
      // 否则 mpv 会在滤镜初始化失败处卡住, 表现就是"一直黑屏不出画"
      if (vf.isNotEmpty && !back.contains("unsharp")) {
        await native.setProperty("vf", "");
        back = (await native.getProperty("vf")).trim();
        _srNote = "本机不支持锐化滤镜, 已自动回退";
      }
      final readScale = (await native.getProperty("scale")).trim();
      _srReadback = "vf:${back.isEmpty ? "(空)" : back} · scale:$readScale";
      _srApplied = back.isNotEmpty && back.contains("unsharp");
    } catch (_) {
      _srApplied = false;
    }
  }

  /// 只设置缩放器相关选项 (起播前调用, 不碰 vf, 避免滤镜失败拖死播放)
  Future<void> _applyScaleOptions() async {
    final native = _player.platform;
    if (native is! NativePlayer) return;
    final p = ShaderTierConfig.profileOf(_tier);
    try {
      await native.setProperty("scale", p.scale);
      await native.setProperty("cscale", "ewa_lanczossoft");
      await native.setProperty("dscale", "mitchell");
      // 抗振铃 + 缩放保细节 + 高光平滑过渡: 让放大后的线条更干净、不糊边
      await native.setProperty("scale-antiring", "0.8");
      await native.setProperty("correct-downscaling", "yes");
      await native.setProperty("sigmoid-upscaling", "yes");
      await native.setProperty("deband", p.deband ? "yes" : "no");
      await native.setProperty("deband-iterations", "2");
      await native.setProperty("deband-threshold", "48");
    } catch (_) {}
  }

  Future<void> _clearShaders() async {
    final native = _player.platform;
    if (native is! NativePlayer) return;
    if (Platform.isAndroid) {
      try {
        await native.setProperty("vf", "");
        await native.setProperty("scale", "bilinear");
        await native.setProperty("cscale", "bilinear");
        await native.setProperty("dscale", "bilinear");
        await native.setProperty("scale-antiring", "0.0");
        await native.setProperty("sigmoid-upscaling", "no");
        await native.setProperty("deband", "no");
        // 回读确认滤镜链真的被清掉了 (部分构建运行中改 vf 不生效)
        final back = (await native.getProperty("vf")).trim();
        _srApplied = back.isNotEmpty;
        _srReadback = back.isEmpty ? "" : "vf:$back";
      } catch (_) {
        _srApplied = false;
        _srReadback = "";
      }
      return;
    }
    await native.setProperty("glsl-shaders", "");
    _srApplied = false;
  }

  Future<void> _toggleSr() async {
    setState(() {
      _srOn = !_srOn;
      if (_srOn) _srNote = ""; // 手动打开时清掉"已自动跳过"的说明
    });
    if (!_srReady) return;   // 着色器未安装, 仅切换 UI 状态
    _srOn ? await _applyAnime4K() : await _clearShaders();
    if (mounted) setState(() {});   // 刷新"超分·开 / 超分·未生效"提示
  }

  /// 超分诊断文本: 着色器解析路径 / mpv 回读值 / 相关日志 / 视频尺寸
  Future<String> _diagText(Map<String, String> props) async {
    final lines = <String>[];
    for (final k in _shaderFiles) {
      try {
        lines.add((await _shaderToDisk(k)).replaceAll("\\", "/"));
      } catch (_) {
        lines.add("$k (解压失败)");
      }
    }
    final paths = lines.join("\n");
    final b = StringBuffer()
      ..writeln("着色器资产: ${_srReady ? "已打包" : "缺失"}")
      ..writeln("超分开关: ${_srOn ? "开" : "关"}")
      ..writeln("mpv 回读(glsl-shaders): ${_srReadback.isEmpty ? "(空)" : _srReadback}")
      ..writeln("着色器条目数: ${_srReadback.split(",").where((e) => e.trim().isNotEmpty).length}")
      ..writeln("分隔符: ${Platform.isWindows ? ";" : ":"}")
      ..writeln()
      ..writeln("解码模式: $_decMode (3 秒稳定测试: ${_decVerified ? "已完成" : "进行中"})")
      ..writeln("硬件解码报错计数: $_hwErrCount")
      ..writeln("候选链: ${_hwdecCandidates.join(" → ")}")
      ..writeln("解码线程数: ${(Platform.numberOfProcessors - 1).clamp(2, 16)}")
      ..writeln("缓存策略: $_cacheMode")
      ..writeln("当前片源: ${_srcIdx + 1}/${_sources.length} ${_srcStatus}")
      ..writeln("截流命中: ${_probeHit.isEmpty ? "(无)" : _probeHit}")
      ..writeln()
      ..writeln("—— mpv 关键属性 ——");
    props.forEach((k, v) => b.writeln("$k = $v"));
    b
      ..writeln()
      ..writeln("磁盘路径:")
      ..writeln(paths)
      ..writeln()
      ..writeln("mpv 着色器日志 (${_srLog.length} 条):")
      ..writeln(_srLog.isEmpty ? "(无, 说明没有编译/加载报错)" : _srLog.join("\n"));
    if (widget.autoDiag) {
      b
        ..writeln()
        ..writeln("—— 全部 mpv 日志 (最近 200 条) ——")
        ..writeln(_allLog.isEmpty ? "(空)" : _allLog.join("\n"));
    }
    return b.toString();
  }

  static const _diagProps = [
    "width",
    "height",
    "video-params/w",
    "video-params/h",
    "video-out-params/w",
    "video-out-params/h",
    "vo-configured",
    "current-vo",
    "hwdec",
    "hwdec-current",
    "vd-lavc-threads",
    "vd-queue-enable",
    "demuxer-max-bytes",
    "demuxer-max-back-bytes",
    "demuxer-readahead-secs",
    "demuxer-cache-duration",
    "idle-active",
    "core-idle",
    "paused-for-cache",
    "media-title",
    "duration",
    "path",
  ];

  /// 读取一组 mpv 属性, 用于判断是否真的在解码 + 超分是否放大了画布
  Future<Map<String, String>> _readProps() async {
    final props = <String, String>{};
    final native = _player.platform;
    if (native is NativePlayer) {
      for (final k in _diagProps) {
        try {
          props[k] = await native.getProperty(k);
        } catch (_) {
          props[k] = "(读取失败)";
        }
      }
    }
    return props;
  }

  /// 自检模式: 把诊断写进临时文件, 便于外部脚本读取核对
  Future<void> _dumpDiag() async {
    final props = await _readProps();
    try {
      File("${Directory.systemTemp.path}/chaoyue_sr_diag.txt")
          .writeAsStringSync(await _diagText(props));
    } catch (_) {}
  }

  /// 超分诊断面板: 展示解析出的着色器路径 / mpv 回读值 / 相关日志,
  /// 用于确认 Anime4K 管线是否真的挂载成功 (而不是 UI 上"看起来开了")
  Future<void> _showDiag() async {
    final props = await _readProps();
    final text = await _diagText(props);
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text("Anime4K 超分诊断"),
        content: SizedBox(
          width: 720,
          child: SingleChildScrollView(
            child: SelectableText(
              text,
              style: const TextStyle(fontSize: 12, height: 1.5),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text("关闭"),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _resumeTipTimer?.cancel();
    _saveTimer?.cancel();
    _perfTimer?.cancel();
    _logSub?.cancel();
    // 退出前把这一集的进度落盘, 下次点进来直接续播
    unawaited(_persist());
    _posN.dispose();
    _posDm.dispose();
    unawaited(_tune.save());   // 声音/画面细调随退出一并落盘
    _player.dispose();
    // 退出播放页时恢复竖屏与系统栏, 否则会带着横屏全屏状态回到列表页
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

@override
  Widget build(BuildContext context) {
    // 全屏: 只有画面层; 竖屏: 顶栏 + 16:9 播放区 + 白色信息面板
    if (_fullscreen) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _toggleFullscreen();
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          body: SafeArea(child: _videoStack(fullscreen: true)),
        ),
      );
    }
    return Scaffold(
      backgroundColor: _kPanelBg,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            _topBar(),
            AspectRatio(aspectRatio: 16 / 9, child: _videoStack()),
            Expanded(child: _panel()),
          ],
        ),
      ),
    );
  }

  /// 顶部返回条: 标题左对齐, 右侧只留下载, 其余控件都收进播放区覆盖层
  Widget _topBar() {
    return Container(
      height: 46,
      color: _kPanelBg,
      child: Row(
        children: [
          IconButton(
            onPressed: () => Navigator.of(context).maybePop(),
            icon: const Icon(Icons.arrow_back_ios_new_rounded,
                size: 18, color: Colors.white),
          ),
          Expanded(
            child: Text(
              widget.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: Colors.white),
            ),
          ),
          IconButton(
            tooltip: "下载本集",
            onPressed: _downloadCurrent,
            icon: const Icon(Icons.download_rounded,
                size: 20, color: Colors.white70),
          ),
        ],
      ),
    );
  }

  /// 画面层: 视频 + 缓冲圈 + 错误卡片 + 自动隐藏的控件覆盖层
  Widget _videoStack({bool fullscreen = false}) {
    return ColoredBox(
      color: Colors.black,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _toggleControls,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 起播前先铺封面图, 出画后自然被视频盖住 —— 不再是"一点播放就黑"
            if (!_firstFrame && widget.cover.isNotEmpty)
              Stack(
                fit: StackFit.expand,
                children: [
                  CoverImage(url: widget.cover, fit: BoxFit.cover),
                  const DecoratedBox(
                    decoration: BoxDecoration(color: Color(0x99000000)),
                  ),
                ],
              ),
            Video(
              controller: _controller,
              controls: NoVideoControls,
              fill: Colors.black,
            ),
            // 弹幕层: 自绘滚动, 跟随播放进度 (暂停时一起停)
            if (_dmOn && _dm.isNotEmpty)
              Positioned.fill(
                child: DanmakuLayer(
                  items: _dm,
                  position: _posDm,
                  enabled: _dmOn,
                  active: _playing,
                  opacity: _dmOpacity,
                ),
              ),
            if (_dmTip.isNotEmpty)
              Positioned(
                left: 10,
                top: 10,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: const Color(0xCC000000),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    _dmTip,
                    style: const TextStyle(fontSize: 10.5, color: Colors.white70),
                  ),
                ),
              ),
            // 无头截流用的隐藏 WebView (直链失效时从播放页抓真实视频流)
            if (_probePage != null) _buildProbe(_probePage!),
            if (_buffering && _errMsg.isEmpty)
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(
                      width: 26,
                      height: 26,
                      child: CircularProgressIndicator(
                          strokeWidth: 2.4, color: Colors.white70),
                    ),
                    const SizedBox(height: 10),
                    // 缓冲时也说句话, 比干转圈有人味
                    MeteorQuip(Quips.bufferingNow(),
                        fontSize: 11,
                        color: Colors.white70,
                        maxLines: 1,
                        iconSize: 13),
                  ],
                ),
              ),
            if (_errMsg.isNotEmpty) _errorLayer(),
            AnimatedOpacity(
              opacity: _controls ? 1 : 0,
              duration: const Duration(milliseconds: 180),
              child: IgnorePointer(
                ignoring: !_controls,
                child: _controlsLayer(fullscreen),
              ),
            ),
            // 续播提示: 显示几秒后自动消失, 也可以直接点「从头播」
            if (_resumeTip.isNotEmpty)
              Positioned(top: 42, left: 12, child: _resumeChip()),
          ],
        ),
      ),
    );
  }

  Widget _controlsLayer(bool fullscreen) {
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x99000000), Color(0x00000000), Color(0xCC000000)],
          stops: [0, 0.42, 1],
        ),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 6, 0),
            child: Row(
              children: [
                if (fullscreen)
                  GestureDetector(
                    onTap: _toggleFullscreen,
                    child: const Padding(
                      padding: EdgeInsets.all(6),
                      child: Icon(Icons.arrow_back_ios_new_rounded,
                          size: 17, color: Colors.white),
                    ),
                  ),
                if (fullscreen)
                  Expanded(
                    child: Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600),
                    ),
                  )
                else
                  const Spacer(),
                // 弹幕开关: 一键开/关, 详细设置收在 ⋯ 里
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    setState(() => _dmOn = !_dmOn);
                    if (_dmOn && _dm.isEmpty && !_dmLoading) {
                      unawaited(_loadDm());
                      if (_dmTip.isNotEmpty) showHint(context, _dmTip);
                    }
                  },
                  child: Padding(
                    // 触控热区放大到 40×40, 小图标也能一点就中
                    padding: const EdgeInsets.all(10),
                    child: Icon(
                      _dmOn ? Icons.forum_rounded : Icons.forum_outlined,
                      size: 20,
                      color: _dmOn ? Colors.white : Colors.white38,
                    ),
                  ),
                ),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _moreMenu,
                  child: const Padding(
                    padding: EdgeInsets.all(10),
                    child: Icon(Icons.more_horiz_rounded,
                        size: 21, color: Colors.white),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: Center(
              child: GestureDetector(
                onTap: () => _player.playOrPause(),
                child: Container(
                  width: 46,
                  height: 46,
                  decoration: const BoxDecoration(
                      color: Color(0x66000000), shape: BoxShape.circle),
                  child: Icon(
                    _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    size: 27,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ),
          _seekBar(fullscreen),
        ],
      ),
    );
  }

  Widget _seekBar(bool fullscreen) {
    final total = _dur.inMilliseconds;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 6, 2),
      child: Row(
        children: [
          // 只让时间与滑杆跟着进度重建, 面板其它部分保持不动 (省去每秒 5 次整页重建)
          Expanded(
            child: ValueListenableBuilder<Duration>(
              valueListenable: _posN,
              builder: (_, p, __) {
                final cur = total <= 0 ? 0 : p.inMilliseconds.clamp(0, total);
                return Row(
                  children: [
                    Text(_fmt(p),
                        style:
                            const TextStyle(color: Colors.white, fontSize: 11)),
                    Expanded(
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 2.4,
                          thumbShape:
                              const RoundSliderThumbShape(enabledThumbRadius: 6),
                          overlayShape: SliderComponentShape.noOverlay,
                          activeTrackColor: kJpRed,
                          inactiveTrackColor: Colors.white30,
                          thumbColor: Colors.white,
                        ),
                        child: Slider(
                          value: total <= 0 ? 0 : cur.toDouble(),
                          max: total <= 0 ? 1 : total.toDouble(),
                          onChanged: total <= 0
                              ? null
                              : (v) => _player
                                  .seek(Duration(milliseconds: v.round())),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
          Text(_fmt(_dur),
              style: const TextStyle(color: Colors.white, fontSize: 11)),
          IconButton(
            onPressed: _epSheet,
            tooltip: "选集",
            icon: const Icon(Icons.format_list_bulleted_rounded,
                size: 19, color: Colors.white),
            visualDensity: VisualDensity.compact,
          ),
          IconButton(
            onPressed: _toggleFullscreen,
            icon: Icon(
              fullscreen
                  ? Icons.fullscreen_exit_rounded
                  : Icons.fullscreen_rounded,
              size: 20,
              color: Colors.white,
            ),
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }

  /// 选集弹层: 与页面同版式的深色面板 (线路横排带角标 + 三列胶囊)
  Future<void> _epSheet() async {
    if (_lines.isEmpty) await _loadLines();
    if (!mounted) return;
    if (_lines.isEmpty) {
      showHint(context, "该片源暂无剧集列表");
      return;
    }
    var line = _curLine.isEmpty ? "${_lines.first["line"]}" : _curLine;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: _kPanelBg,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final eps = <Map>[
            for (final l in _lines)
              if ("${l["line"]}" == line)
                ...((l["episodes"] as List?) ?? []).whereType<Map>(),
          ];
          final list = _epAsc ? eps : eps.reversed.toList();
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(ctx).size.height * 0.68),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 14, 8, 2),
                    child: Row(
                      children: [
                        Text("选集 · 共 ${eps.length} 集",
                            style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w900,
                                color: Colors.white)),
                        const Spacer(),
                        TextButton(
                          onPressed: () => setSheet(() => _epAsc = !_epAsc),
                          child: Text(_epAsc ? "正序" : "倒序",
                              style: const TextStyle(
                                  fontSize: 12, color: _kMutedDark)),
                        ),
                      ],
                    ),
                  ),
                  if (_lines.length > 1)
                    _lineStrip(line, (id) => setSheet(() => line = id)),
                  const SizedBox(height: 10),
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                      child: LayoutBuilder(
                        builder: (_, c) {
                          const cols = 3;
                          final w = (c.maxWidth - (cols - 1) * 8) / cols;
                          return Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final e in list)
                                SizedBox(
                                    width: w, height: 40, child: _epPill(line, e)),
                            ],
                          );
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// 「更多」弹层: 超分 / 弹幕 / 解码器 / 换源 / 下载都收进来, 画面上只留播放与进度
  ///
  /// 弹层用 StatefulBuilder 单独重建: 旧写法只 setState 页面, 弹层里的开关值
  /// 不会重绘, 用户点超分/弹幕看着"没反应"。
  Future<void> _moreMenu() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(14))),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SwitchListTile(
                  dense: true,
                  title: const Text("超分增强",
                      style: TextStyle(fontSize: 13.5)),
                  subtitle: Text(
                    _srNote.isNotEmpty
                        ? _srNote
                        : (_srReady
                            ? (_srOn ? "已开启 · " : "已关闭 · ") +
                                ShaderTierLabels.of(_tier)
                            : "着色器未随包安装"),
                    style: const TextStyle(fontSize: 11),
                  ),
                  value: _srOn,
                  activeColor: kJpRed,
                  onChanged: (_) async {
                    await _toggleSr();
                    if (!_srReady && ctx.mounted) {
                      showHint(ctx, "超分资源缺失，请更新到最新版本");
                    }
                    if (ctx.mounted) setSheet(() {});
                    if (mounted) setState(() {});
                  },
                ),
                SwitchListTile(
                  dense: true,
                  title: const Text("弹幕", style: TextStyle(fontSize: 13.5)),
                  subtitle: Text(
                    _dmLoading
                        ? "正在取这一集的弹幕…"
                        : (_dm.isEmpty
                            ? "这一集暂无弹幕 (也可能是 B 站还没收录)"
                            : "${_dm.length} 条 · 含你自己发的"),
                    style: const TextStyle(fontSize: 11),
                  ),
                  value: _dmOn,
                  activeColor: kJpRed,
                  onChanged: (v) {
                    setSheet(() => _dmOn = v);
                    if (mounted) setState(() {});
                    if (v && _dm.isEmpty && !_dmLoading) {
                      unawaited(_loadDm());
                      if (_dmTip.isNotEmpty && ctx.mounted) {
                        showHint(ctx, _dmTip);
                      }
                    }
                  },
                ),
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.mode_comment_outlined, size: 18),
                  title: const Text("发一条弹幕", style: TextStyle(fontSize: 13.5)),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _sendDanmaku();
                  },
                ),
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.opacity_rounded, size: 18),
                  title: const Text("弹幕透明度", style: TextStyle(fontSize: 13.5)),
                  trailing: Text("${(_dmOpacity * 100).round()}%",
                      style: const TextStyle(fontSize: 12, color: kMuted)),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _dmOpacitySheet();
                  },
                ),
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.memory_rounded, size: 18),
                  title: const Text("解码方式", style: TextStyle(fontSize: 13.5)),
                  subtitle: Text("当前: $_decMode",
                      style: const TextStyle(fontSize: 11)),
                  trailing: Text(
                      _decOverride == null
                          ? "跟随档位"
                          : DecodePref.labelOf(_decOverride!),
                      style: const TextStyle(fontSize: 12, color: kMuted)),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _decoderSheet();
                  },
                ),
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.format_list_bulleted_rounded, size: 18),
                  title: const Text("选集", style: TextStyle(fontSize: 13.5)),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _epSheet();
                  },
                ),
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.tune, size: 18),
                  title: const Text("画质档位", style: TextStyle(fontSize: 13.5)),
                  subtitle: Text(
                      ShaderTierConfig.profileOf(_tier).desc,
                      style: const TextStyle(fontSize: 11)),
                  trailing: Text(ShaderTierLabels.of(_tier),
                      style: const TextStyle(fontSize: 12, color: kMuted)),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _tierMenu();
                  },
                ),
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.volume_up_rounded, size: 18),
                  title: const Text("声音", style: TextStyle(fontSize: 13.5)),
                  trailing: _trailText(_tune.audioSummary),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _audioSheet();
                  },
                ),
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.palette_outlined, size: 18),
                  title: const Text("画面细调", style: TextStyle(fontSize: 13.5)),
                  trailing: _trailText(_tune.pictureSummary),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _pictureSheet();
                  },
                ),
                if (_sources.length > 1)
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.swap_horiz, size: 18),
                    title: const Text("换一个片源", style: TextStyle(fontSize: 13.5)),
                    onTap: () {
                      Navigator.of(ctx).pop();
                      _openIndex((_srcIdx + 1) % _sources.length);
                    },
                  ),
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.download_rounded, size: 18),
                  title: const Text("下载本集", style: TextStyle(fontSize: 13.5)),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _downloadCurrent();
                  },
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 解码方式: 跟随画质档位 / 自动 / 硬件 / 软件
  ///
  /// 一般不用动这里, 选「跟随档位」即可; 个别机型硬解花屏、或片源编码
  /// 解不出来时, 再手动指定。
  Future<void> _decoderSheet() async {
    final pickedRaw = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(14))),
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(18, 14, 18, 6),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text("解码方式",
                      style:
                          TextStyle(fontSize: 15, fontWeight: FontWeight.w900)),
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(18, 0, 18, 10),
                child: Text(
                  "内置 H.264 / H.265 / AV1 / VP9 解码。跟随档位 = 由画质档位"
                  "自动决定（流畅/均衡/画质用硬解，兼容模式用软解）。",
                  style: TextStyle(fontSize: 11, color: kMuted),
                ),
              ),
              ListTile(
                dense: true,
                title: const Text("跟随画质档位",
                    style: TextStyle(fontSize: 13.5)),
                subtitle: Text(
                    "当前档位: ${ShaderTierLabels.of(_tier)} → "
                    "${DecodePref.labelOf(_decEff)}",
                    style: const TextStyle(fontSize: 11)),
                trailing: _decOverride == null
                    ? const Icon(Icons.check_rounded, size: 18, color: kJpRed)
                    : null,
                onTap: () => Navigator.of(ctx).pop(""),
              ),
              for (final m in DecodeMode.values)
                ListTile(
                  dense: true,
                  title: Text(DecodePref.labelOf(m),
                      style: const TextStyle(fontSize: 13.5)),
                  trailing: _decOverride == m
                      ? const Icon(Icons.check_rounded, size: 18, color: kJpRed)
                      : null,
                  onTap: () => Navigator.of(ctx).pop(m.name),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
    if (pickedRaw == null || !mounted) return;
    DecodeMode? picked;
    for (final m in DecodeMode.values) {
      if (m.name == pickedRaw) picked = m;
    }
    _decOverride = picked;
    if (picked == null) {
      await DecodePref.clear();
    } else {
      await DecodePref.save(picked);
    }
    final native = _player.platform;
    if (native is NativePlayer) {
      await native.setProperty("hwdec", _hwdecProp);
    }
    if (mounted) {
      setState(() => _decMode = picked == null
          ? "跟随档位 · ${DecodePref.labelOf(_decEff)}"
          : DecodePref.labelOf(picked));
      showHint(context, "解码方式: ${_decMode}");
    }
  }

  /// 续播提示条: 「已续播至 12:34 · 从头播」
  Widget _resumeChip() {
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 3, 2, 3),
      decoration: BoxDecoration(
        color: const Color(0xD91A1C20),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white24),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.history_rounded, size: 13, color: Colors.white70),
          const SizedBox(width: 5),
          Text(_resumeTip,
              style: const TextStyle(fontSize: 11, color: Colors.white)),
          TextButton(
            onPressed: () {
              _player.seek(Duration.zero);
              setState(() => _resumeTip = "");
            },
            style: TextButton.styleFrom(
              foregroundColor: kJpRed,
              minimumSize: Size.zero,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              textStyle:
                  const TextStyle(fontSize: 11, fontWeight: FontWeight.w800),
            ),
            child: const Text("从头播"),
          ),
        ],
      ),
    );
  }

  Widget _errorLayer() {
    return Center(
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 24),
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        decoration: BoxDecoration(
          color: const Color(0xE6000000),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white24),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, color: Colors.white70, size: 26),
            const SizedBox(height: 8),
            Text(
              _errMsg,
              textAlign: TextAlign.center,
              style: const TextStyle(
                  color: Colors.white70, fontSize: 12, height: 1.6),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _whiteBtn("重试", () {
                  setState(() {
                    _errMsg = "";
                    _firstFrame = false;
                  });
                  _openIndex(_srcIdx);
                }),
                if (_sources.length > 1) ...[
                  const SizedBox(width: 10),
                  _whiteBtn("换一个片源", () {
                    setState(() {
                      _errMsg = "";
                      _firstFrame = false;
                    });
                    _openIndex((_srcIdx + 1) % _sources.length);
                  }),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _whiteBtn(String text, VoidCallback onTap) {
    return OutlinedButton(
      onPressed: onTap,
      style: OutlinedButton.styleFrom(
        foregroundColor: Colors.white,
        side: const BorderSide(color: Colors.white54, width: 1.2),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
      ),
      child: Text(text),
    );
  }

  // ---------------------------------------------------------------------------
  // 下方信息面板: 版式对齐 B 站番剧播放页
  //   深色底 + 「详情 / 评论」tab → 状态提示行 → 封面信息卡 → 操作行
  //   → 线路选择 (带集数角标) → 三列选集 → 相关动画
  // ---------------------------------------------------------------------------

  static const Color _kPanelBg = Color(0xFF0E0F11);
  static const Color _kCardBg = Color(0xFF1A1C20);
  static const Color _kLineColor = Color(0xFF23262C);
  static const Color _kMutedDark = Color(0xFF8A8F98);
  static const Color _kTextDark = Color(0xFFD6D9DE);

  Widget _panel() {
    return Container(
      color: _kPanelBg,
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          _tabRow(),
          // 详情/介绍切换: 220ms 淡入 + 轻移, 不打断阅读位置
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 220),
            switchInCurve: Curves.easeOut,
            switchOutCurve: Curves.easeIn,
            transitionBuilder: (child, anim) => FadeTransition(
              opacity: anim,
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: const Offset(0, 0.02),
                  end: Offset.zero,
                ).animate(anim),
                child: child,
              ),
            ),
            child: KeyedSubtree(
              key: ValueKey<int>(_tab),
              child: _tab == 0
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: _detailTab(),
                    )
                  : _introTab(),
            ),
          ),
        ],
      ),
    );
  }

  /// 详情 / 介绍 tab + 设置入口 (换片源收到线路行里, 这里不再重复)
  Widget _tabRow() {
    return Container(
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: Color(0xFF202329))),
      ),
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 6),
      child: Row(
        children: [
          _tabItem("详情", 0),
          const SizedBox(width: 22),
          _tabItem("介绍", 1),
          const Spacer(),
          IconButton(
            onPressed: _moreMenu,
            icon: const Icon(Icons.tune, size: 18, color: _kMutedDark),
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }

  Widget _tabItem(String label, int idx) {
    final on = _tab == idx;
    return GestureDetector(
      onTap: () {
        setState(() => _tab = idx);
        if (idx == 1) unawaited(_loadBgm());
      },
      behavior: HitTestBehavior.opaque,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 15,
              fontWeight: on ? FontWeight.w900 : FontWeight.w600,
              color: on ? Colors.white : _kMutedDark,
            ),
          ),
          const SizedBox(height: 4),
          Container(
            width: 18,
            height: 3,
            decoration: BoxDecoration(
              color: on ? kJpRed : Colors.transparent,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _detailTab() {
    final eps = _episodesOf(_curLine);
    final list = _epAsc ? eps : eps.reversed.toList();
    return [
      _infoCard(),
      _actionRow(),
      _adNotice(),
      if (_lines.length > 1) ...[
        const SizedBox(height: 12),
        _lineRow(),
      ],
      const SizedBox(height: 10),
      if (list.isEmpty)
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 16, 16, 16),
          child: Text("该片源暂无可选集数",
              style: TextStyle(fontSize: 12.5, color: _kMutedDark)),
        )
      else
        _epGrid(list),
      const SizedBox(height: 20),
      _relatedSection(),
      const SizedBox(height: 24),
    ];
  }

  /// 封面 + 标题 + 年份地区分类 + 右侧箭头 (箭头回到详情页)
  Widget _infoCard() {
    final tags = [
      if (_bgm != null && _bgm!.score > 0) "★ ${_bgm!.score.toStringAsFixed(1)}",
      if ("${_meta?["year"] ?? ""}".isNotEmpty) "${_meta!["year"]}",
      if ("${_meta?["region"] ?? ""}".isNotEmpty) "${_meta!["region"]}",
      if ("${_meta?["types"] ?? ""}".isNotEmpty) "${_meta!["types"]}",
    ].join("  ·  ");
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: SizedBox(
              width: 56,
              height: 76,
              child: CoverImage(url: _metaCover),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _metaTitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 15.5,
                      height: 1.35,
                      fontWeight: FontWeight.w800,
                      color: Colors.white),
                ),
                const SizedBox(height: 7),
                Text(
                  tags.isEmpty ? "暂无简介" : tags,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11.5, color: _kMutedDark),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 操作行: 只留收藏与下载 (换源/排序各归各位)
  Widget _actionRow() {
    Widget item(IconData ic, String label, VoidCallback onTap,
            {bool active = false}) =>
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(ic,
                    size: 17,
                    color: active ? kJpRed : const Color(0xFFC9CDD4)),
                const SizedBox(width: 6),
                Text(label,
                    style: TextStyle(
                        fontSize: 12,
                        color: active ? kJpRed : const Color(0xFFC9CDD4))),
              ],
            ),
          ),
        );
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
      child: Row(
        children: [
          item(_fav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
              _fav ? "已追" : "追番", _toggleFav,
              active: _fav),
          const SizedBox(width: 14),
          item(Icons.download_rounded, "下载", _downloadCurrent),
          const Spacer(),
        ],
      ),
    );
  }

  /// 片源广告提示: 贴片/浮窗广告由第三方片源插入, 明确标注并提醒不要相信
  Widget _adNotice() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
      child: Container(
        padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
        decoration: BoxDecoration(
          color: const Color(0xFF221A11),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(color: const Color(0xFF5C4520), width: 1),
        ),
        child: const Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text("⚠️", style: TextStyle(fontSize: 13, height: 1.3)),
            SizedBox(width: 7),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text("片源广告提示",
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFFE0B44A))),
                  SizedBox(height: 3),
                  Text(
                    "画面中的贴片、浮窗、角标广告均由第三方片源方插入，本应用无法过滤。"
                    "请勿相信其中的充值、加群、赌博、私服、二维码等宣传，谨防诈骗；"
                    "广告过多可在下方切换线路。",
                    style: TextStyle(fontSize: 11, height: 1.65, color: _kMutedDark),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 线路横排: 当前线路用红框 + 喇叭图标, 右上角挂集数角标
  Widget _lineRow() =>
      _lineStrip(_curLine, (id) => _switchEp(id, _firstEpOf(id)));

  /// 线路横排 (播放面板与选集弹层共用), active 为当前高亮线路
  Widget _lineStrip(String active, void Function(String id) onPick) {
    return SizedBox(
      height: 48,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 5, 16, 5),
        itemCount: _lines.length,
        separatorBuilder: (_, __) => const SizedBox(width: 10),
        itemBuilder: (_, i) {
          final l = _lines[i];
          final lineId = "${l["line"]}";
          final on = lineId == active;
          final name = "${l["name"] ?? lineId}";
          return GestureDetector(
            onTap: () => onPick(lineId),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 13),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: on ? const Color(0xFF2A1416) : _kCardBg,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Text(
                name,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: on ? FontWeight.w800 : FontWeight.w500,
                  color: on ? kJpRed : _kTextDark,
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// 选集: 一行标题(集数 + 正序切换) + 三列轻胶囊
  Widget _epGrid(List<Map> eps) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 14, 8),
          child: Row(
            children: [
              Text("选集 ${eps.length} 集",
                  style: const TextStyle(fontSize: 12.5, color: _kMutedDark)),
              const Spacer(),
              GestureDetector(
                onTap: () => setState(() => _epAsc = !_epAsc),
                behavior: HitTestBehavior.opaque,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 4, vertical: 4),
                  child: Row(
                    children: [
                      Text(_epAsc ? "正序" : "倒序",
                          style: const TextStyle(
                              fontSize: 11.5, color: _kMutedDark)),
                      const Icon(Icons.swap_vert_rounded,
                          size: 13, color: _kMutedDark),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: LayoutBuilder(
            builder: (_, c) {
              const cols = 3;
              final w = (c.maxWidth - (cols - 1) * 8) / cols;
              return Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final e in eps)
                    SizedBox(width: w, height: 38, child: _epPill(_curLine, e)),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _epPill(String line, Map e) {
    final ep = "${e["ep"]}";
    final on = ep == _curEp;
    return GestureDetector(
      onTap: () => _switchEp(line, ep),
      child: Container(
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: on ? const Color(0xFF2A1416) : _kCardBg,
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
              color: on ? kJpRed : Colors.transparent, width: 1.2),
        ),
        child: Text(
          "${e["name"] ?? ep}",
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            fontWeight: on ? FontWeight.w800 : FontWeight.w600,
            color: on ? kJpRed : _kTextDark,
          ),
        ),
      ),
    );
  }

  /// 相关动画: 首页热门里取几条 (排除当前番)
  Widget _relatedSection() {
    if (_related.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Row(
            children: [
              Icon(Icons.play_circle_outline_rounded,
                  size: 17, color: _kTextDark),
              SizedBox(width: 6),
              Text("相关动画",
                  style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w900,
                      color: Colors.white)),
            ],
          ),
        ),
        for (final a in _related)
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => openAnimeDetail(context,
                id: a.id, title: a.title, cover: a.cover),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
              child: Row(
                children: [
                  SizedBox(
                    width: 104,
                    height: 58,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(7),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          CoverImage(url: a.cover),
                          if (a.ep.isNotEmpty)
                            Positioned(
                              right: 0,
                              bottom: 0,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 4, vertical: 1),
                                color: const Color(0xB3000000),
                                child: Text(
                                  a.ep,
                                  maxLines: 1,
                                  style: const TextStyle(
                                      fontSize: 8.5,
                                      color: Colors.white,
                                      fontWeight: FontWeight.w600),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(a.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: Colors.white)),
                        const SizedBox(height: 4),
                        Text(
                          [
                            if (a.year.isNotEmpty) a.year,
                            if (a.remark.isNotEmpty) a.remark,
                          ].join(" · "),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 11, color: _kMutedDark),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  /// 介绍页小标题
  Widget _darkTitle(String text) => Text(text,
      style: const TextStyle(
          fontSize: 13.5, fontWeight: FontWeight.w900, color: Colors.white));

  /// 制作信息表 (动画制作 / 导演 / 音乐 / 取景地 …)
  Widget _infoBox(List<List<String>> rows) {
    if (rows.isEmpty) {
      return const Text("Bangumi 暂未收录制作信息",
          style: TextStyle(fontSize: 11.5, color: _kMutedDark));
    }
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 5, 12, 5),
      decoration: BoxDecoration(
        color: _kCardBg,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        children: [
          for (final r in rows)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 72,
                    child: Text(r[0],
                        style: const TextStyle(
                            fontSize: 11.5, color: _kMutedDark)),
                  ),
                  Expanded(
                    child: Text(r[1],
                        style: const TextStyle(
                            fontSize: 12,
                            height: 1.55,
                            color: _kTextDark)),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// 角色 + 声优 (两列流式小卡)
  Widget _charWrap(List<BangumiCharacter> chars) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final c in chars)
          Container(
            width: 158,
            padding: const EdgeInsets.fromLTRB(9, 7, 9, 7),
            decoration: BoxDecoration(
              color: _kCardBg,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(c.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: Colors.white)),
                const SizedBox(height: 2),
                Text(
                  c.actors.isEmpty
                      ? (c.relation.isEmpty ? "—" : c.relation)
                      : "CV ${c.actors.join(" / ")}",
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      const TextStyle(fontSize: 10.5, color: _kMutedDark),
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// 介绍页: 用 Bangumi 的资料替换评论 (评分 / 放送信息 / 标签 / 完整简介)
  Widget _introTab() {
    if (_bgmLoading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 48),
        child: Center(
          child: SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(strokeWidth: 2.2, color: kJpRed),
          ),
        ),
      );
    }
    final b = _bgm;
    if (b == null) return _localIntro();

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 评分条: 大号分数 + 排名 + 评分人数
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                b.score <= 0 ? "--" : b.score.toStringAsFixed(1),
                style: const TextStyle(
                    fontSize: 30,
                    fontWeight: FontWeight.w900,
                    color: kJpRed,
                    height: 1),
              ),
              const SizedBox(width: 6),
              const Padding(
                padding: EdgeInsets.only(bottom: 3),
                child: Text("Bangumi 评分",
                    style: TextStyle(fontSize: 11.5, color: _kMutedDark)),
              ),
              const Spacer(),
              if (b.rank > 0)
                Text("#${b.rank}",
                    style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFFE0B44A))),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            [
              if (b.date.isNotEmpty) b.date,
              if (b.platform.isNotEmpty) b.platform,
              if (b.eps > 0) "${b.eps} 话",
              if (b.votes > 0) "${b.votes} 人评分",
            ].join(" · "),
            style: const TextStyle(fontSize: 11.5, color: _kMutedDark),
          ),
          if (b.name.isNotEmpty && b.name != b.nameCn) ...[
            const SizedBox(height: 4),
            Text(b.name,
                style: const TextStyle(fontSize: 11.5, color: _kMutedDark)),
          ],
          if (b.tags.isNotEmpty) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final t in b.tags)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                    decoration: BoxDecoration(
                      color: _kCardBg,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(t,
                        style: const TextStyle(
                            fontSize: 11, color: _kTextDark)),
                  ),
              ],
            ),
          ],
          if (b.infobox.isNotEmpty ||
              _chars.isNotEmpty ||
              _charsLoading ||
              _charsFailed ||
              b.source == "bangumi") ...[
            const SizedBox(height: 16),
            _darkTitle("制作信息"),
            const SizedBox(height: 8),
            _infoBox(b.infobox),
            const SizedBox(height: 16),
            Row(
              children: [
                _darkTitle("角色 & 声优"),
                if (_charsLoading) ...[
                  const SizedBox(width: 8),
                  const SizedBox(
                    width: 11,
                    height: 11,
                    child: CircularProgressIndicator(
                        strokeWidth: 1.6, color: _kMutedDark),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 8),
            _chars.isNotEmpty
                ? _charWrap(_chars)
                : GestureDetector(
                    onTap: _charsLoading ? null : _retryChars,
                    child: Text(
                      _charsLoading
                          ? "角色与声优获取中…"
                          : (_charsFailed
                              ? "角色资料获取失败（Bangumi 线路繁忙），点此重试 ›"
                              : "Bangumi 暂未收录角色信息"),
                      style: TextStyle(
                          fontSize: 11.5,
                          color: _charsFailed
                              ? const Color(0xFFE0B44A)
                              : _kMutedDark),
                    ),
                  ),
          ],
          const SizedBox(height: 16),
          const Text("简介",
              style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w900,
                  color: Colors.white)),
          const SizedBox(height: 8),
          SelectableText(
            b.summary.isEmpty ? "Bangumi 暂无简介" : b.summary,
            style: const TextStyle(
                fontSize: 12.5, height: 1.9, color: _kTextDark),
          ),
          const SizedBox(height: 14),
          Text(
            "数据来源：${b.sourceLabel}${b.source == "bangumi" ? "（bgm.tv）" : "（anilist.co）"} · 条目 ID ${b.id}\n"
            "Bangumi 不可达时自动以 AniList 兜底并标注来源；评分、简介、角色声优与制作信息版权归 Bangumi / AniList 及原作者所有，"
            "本应用仅作学习交流展示，不提供任何资源存储。\n"
            "片源画面内的任何广告（贴片、浮窗、二维码等）均由第三方片源方插入，与本应用无关，请勿相信其中宣传。",
            style: const TextStyle(
                fontSize: 10.5, height: 1.7, color: Color(0xFF5B616B)),
          ),
          if (b.source != "bangumi") ...[
            const SizedBox(height: 8),
            GestureDetector(
              onTap: _retryBgm,
              child: const Text("重新获取 Bangumi 资料 ›",
                  style: TextStyle(fontSize: 11, color: Color(0xFFE0B44A))),
            ),
          ],
        ],
      ),
    );
  }

  /// 拉 Bangumi 资料 (介绍页): 先出评分/简介, 角色声优随后补上
  Future<void> _loadBgm() async {
    if (_bgmLoading) return;
    if (_bgm != null) return;
    setState(() => _bgmLoading = true);
    final info = await Bangumi.I.lookup(_metaTitle);
    if (!mounted) return;
    setState(() {
      _bgm = info;
      _bgmLoading = false;
      _charsLoading = info != null && info.id > 0 && info.source == "bangumi";
    });
    if (info == null) return;
    if (info.source != "bangumi") {
      // Bangumi 不可达: 退到 AniList, 角色/制作信息已随查询一起带回来
      setState(() {
        _chars = info.characters;
        _charsFailed = false;
        _charsLoading = false;
      });
      return;
    }
    final cs = await Bangumi.I.characters(info.id);
    if (!mounted) return;
    setState(() {
      if (cs != null) _chars = cs;
      _charsFailed = cs == null;
      _charsLoading = false;
    });
  }

  /// 角色资料单独重试 (Bangumi 线路时好时坏)
  Future<void> _retryChars() async {
    final b = _bgm;
    if (b == null || b.id <= 0 || _charsLoading) return;
    setState(() {
      _charsLoading = true;
      _charsFailed = false;
    });
    final cs = await Bangumi.I.characters(b.id);
    if (!mounted) return;
    setState(() {
      if (cs != null) _chars = cs;
      _charsFailed = cs == null;
      _charsLoading = false;
    });
  }

  /// 整条资料重试 (当前是 AniList 兜底 / 加载失败时)
  Future<void> _retryBgm() async {
    Bangumi.I.forget(_metaTitle);
    if (!mounted) return;
    setState(() {
      _bgm = null;
      _chars = const [];
      _charsFailed = false;
    });
    await _loadBgm();
  }

  /// 本地简介兜底: 直接用片源详情里的完整简介, 不依赖任何外部接口
  Widget _localIntro() {
    final intro = "${_meta?["intro_full"] ?? _meta?["intro"] ?? ""}".trim();
    final meta = [
      if ("${_meta?["year"] ?? ""}".isNotEmpty) "${_meta!["year"]}",
      if ("${_meta?["region"] ?? ""}".isNotEmpty) "${_meta!["region"]}",
      if ("${_meta?["status"] ?? ""}".isNotEmpty) "${_meta!["status"]}",
      if ("${_meta?["types"] ?? ""}".isNotEmpty) "${_meta!["types"]}",
    ].join(" · ");
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_bgmLoading)
            const Row(
              children: [
                SizedBox(
                    width: 11,
                    height: 11,
                    child: CircularProgressIndicator(
                        strokeWidth: 1.6, color: _kMutedDark)),
                SizedBox(width: 6),
                Text("评分与标签获取中…",
                    style: TextStyle(fontSize: 10.5, color: _kMutedDark)),
              ],
            )
          else
            GestureDetector(
              onTap: _loadBgm,
              child: const Text("加载 Bangumi 资料（评分 / 角色 / 声优 / 制作公司）›",
                  style: TextStyle(fontSize: 11, color: Color(0xFF5B616B))),
            ),
          if (meta.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(meta,
                style: const TextStyle(fontSize: 11.5, color: _kMutedDark)),
          ],
          const SizedBox(height: 14),
          const Text("简介",
              style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w900,
                  color: Colors.white)),
          const SizedBox(height: 8),
          SelectableText(
            intro.isEmpty ? "暂无简介" : intro,
            style: const TextStyle(
                fontSize: 12.5, height: 1.9, color: _kTextDark),
          ),
          const SizedBox(height: 14),
          const Text(
            "数据来源：Bangumi 番组计划（bgm.tv）；不可达时自动以 AniList（anilist.co）兜底并标注。"
            "评分与简介版权归 Bangumi / AniList 及原作者所有，本应用仅作学习交流展示。\n"
            "片源画面内的任何广告（贴片、浮窗、二维码等）均由第三方片源方插入，与本应用无关，请勿相信其中宣传。",
            style: TextStyle(
                fontSize: 10.5, height: 1.7, color: Color(0xFF5B616B)),
          ),
        ],
      ),
    );
  }

  /// 追番 (本机收藏)
  Future<void> _toggleFav() async {
    if (_sources.isEmpty) return;
    final id = _sources[_srcIdx].id;
    final rows = await LocalStore.readList("favs");
    final has = rows.any((e) => "${e["id"]}" == id);
    if (has) {
      await LocalStore.writeList(
          "favs", rows.where((e) => "${e["id"]}" != id).toList());
      if (!mounted) return;
      setState(() => _fav = false);
      showHint(context, "已取消追番");
    } else {
      await LocalStore.writeList("favs", [
        {"id": id, "title": _metaTitle, "cover": _metaCover, "ep": ""},
        ...rows,
      ]);
      if (!mounted) return;
      setState(() => _fav = true);
      showHint(context, "已加入追番");
    }
  }

  Future<void> _loadFav() async {
    if (_sources.isEmpty) return;
    final id = _sources[_srcIdx].id;
    final rows = await LocalStore.readList("favs");
    final hit = rows.any((e) => "${e["id"]}" == id);
    if (mounted) setState(() => _fav = hit);
  }

  /// 相关动画: 首页热门里取几条, 排除当前番
  Future<void> _loadRelated() async {
    // 相关动画要"同类型", 不能拿首页列表凑数 (以前首页前 6 条跟本番毫无关系)
    final cur = _metaTitle;
    final curKey = _normKw(cur);
    final types = "${_meta?["types"] ?? ""}"
        .split(",")
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    var raw = const <Map>[];
    try {
      if (types.isNotEmpty) {
        final j = await ApiClient.I
            .getJson("/api/anime/catalog", {"page": 1, "genre": types.first, "order": "hot"});
        raw = ((j["items"] ?? const []) as List).whereType<Map>().toList();
      }
      if (raw.isEmpty) {
        final j = await ApiClient.I.getJson("/api/anime/search", {"kw": cur});
        raw = ((j["items"] ?? const []) as List).whereType<Map>().toList();
      }
    } catch (_) {
      return;
    }
    final seen = <String>{curKey};
    final list = <Anime>[];
    for (final e in raw) {
      final a = Anime.fromJson(Map<String, dynamic>.from(e));
      final k = _normKw(a.title);
      if (k.isEmpty || seen.contains(k)) continue;
      // 同系列的多季 (「XX 第二季」) 也算本番自己, 不放进来
      if (k.contains(curKey) || curKey.contains(k)) continue;
      seen.add(k);
      list.add(a);
      if (list.length >= 8) break;
    }
    if (mounted) setState(() => _related = list);
  }

  /// 去掉季数/年份/空白, 用来判断两条是不是同一部
  static String _normKw(String s) => s
      .replaceAll(RegExp(r"第\s*[0-9一二三四五六七八九十]+\s*[季期部篇]"), "")
      .replaceAll(RegExp(r"[（(【\[]?\s*(19|20)\d{2}\s*[)）】\]]?"), "")
      .replaceAll(RegExp(r"\s+"), "")
      .trim();

  List<Map> _episodesOf(String line) {
    for (final l in _lines) {
      if ("${l["line"]}" == line) {
        return ((l["episodes"] as List?) ?? []).whereType<Map>().toList();
      }
    }
    return const [];
  }

  String _firstEpOf(String line) {
    final eps = _episodesOf(line);
    return eps.isEmpty ? "" : "${eps.first["ep"]}";
  }

  /// 画质档位选择 (移动端用底部弹层, 比右上角菜单更好点)
  Future<void> _tierMenu() async {
    final t = await showModalBottomSheet<ShaderTier>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(14))),
      builder: (_) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text("画质档位",
                      style:
                          TextStyle(fontSize: 15, fontWeight: FontWeight.w900)),
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    "每档同时设定解码方式（硬解/软解）、缩放锐化强度与预读缓冲，"
                    "按手机性能选即可；选完立刻生效。",
                    style: TextStyle(fontSize: 11, color: kMuted),
                  ),
                ),
              ),
              for (final x in ShaderTier.values)
                ListTile(
                  dense: true,
                  title: Text(ShaderTierLabels.of(x),
                      style: const TextStyle(fontSize: 13.5)),
                  subtitle: Text(
                    "${ShaderTierConfig.profileOf(x).desc} · "
                    "${DecodePref.labelOf(ShaderTierConfig.profileOf(x).decoder)}",
                    style: const TextStyle(fontSize: 11),
                  ),
                  trailing: x == _tier
                      ? const Icon(Icons.check, color: kJpRed, size: 18)
                      : null,
                  onTap: () => Navigator.of(context).pop(x),
                ),
              const SizedBox(height: 10),
            ],
          ),
        ),
      ),
    );
    if (t != null) await _pickTier(t);
  }

  /// 弹幕透明度: 觉得挡画面就调低 (最低 20%)
  Future<void> _dmOpacitySheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(14))),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 18, 22),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text("弹幕透明度",
                    style:
                        TextStyle(fontSize: 15, fontWeight: FontWeight.w900)),
                const SizedBox(height: 2),
                Text("${(_dmOpacity * 100).round()}% · 调到 30% 以下基本不挡画面",
                    style: const TextStyle(fontSize: 11.5, color: kMuted)),
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2.4,
                    thumbShape:
                        const RoundSliderThumbShape(enabledThumbRadius: 6),
                    overlayShape: SliderComponentShape.noOverlay,
                    activeTrackColor: kJpRed,
                  ),
                  child: Slider(
                    value: _dmOpacity,
                    min: 0.2,
                    max: 1,
                    divisions: 8,
                    onChanged: (v) {
                      setState(() => _dmOpacity = v);
                      setSheet(() {});
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 弹层右侧说明 (长文本截断, 避免把 ListTile 撑破)
  Widget _trailText(String text) => SizedBox(
        width: 128,
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.right,
          style: const TextStyle(fontSize: 11.5, color: kMuted),
        ),
      );

  /// 通用滑杆行: 左标题 + 右数值 + 下方滑杆
  Widget _tuneSlider({
    required String label,
    required double value,
    required double min,
    required double max,
    required String valueText,
    required ValueChanged<double> onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(label, style: const TextStyle(fontSize: 12.5)),
            const Spacer(),
            Text(valueText,
                style: const TextStyle(fontSize: 11.5, color: kMuted)),
          ],
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 2.4,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
            overlayShape: SliderComponentShape.noOverlay,
            activeTrackColor: kJpRed,
          ),
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            onChanged: onChanged,
          ),
        ),
      ],
    );
  }

  /// 音轨语言的中文名 (片源常用三字母代码)
  static String _langLabel(String lang) {
    switch (lang.toLowerCase()) {
      case "jpn":
      case "ja":
        return "日语";
      case "chi":
      case "zho":
      case "zh":
        return "国语";
      case "eng":
      case "en":
        return "英语";
      case "kor":
      case "ko":
        return "韩语";
      case "yue":
        return "粤语";
    }
    return lang.toUpperCase();
  }

  /// 声音弹层: 立体音效 / 对白增强 / 音量 / 音轨 (对应电脑端「声音」设置)
  Future<void> _audioSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(14))),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final tracks = _player.state.tracks.audio;
          final curId = _player.state.track.audio.id;
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(ctx).size.height * 0.72),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text("声音",
                        style: TextStyle(
                            fontSize: 15, fontWeight: FontWeight.w900)),
                    const SizedBox(height: 2),
                    Text(_tune.audioSummary,
                        style: const TextStyle(fontSize: 11, color: kMuted)),
                    const SizedBox(height: 4),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: const Text("立体音效",
                          style: TextStyle(fontSize: 13.5)),
                      subtitle: const Text("拉开两侧声场, 建议戴耳机",
                          style: TextStyle(fontSize: 11)),
                      value: _tune.stereo,
                      activeColor: kJpRed,
                      onChanged: (v) async {
                        _tune.stereo = v;
                        await _applyAudio();
                        setSheet(() {});
                      },
                    ),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: const Text("对白增强",
                          style: TextStyle(fontSize: 13.5)),
                      subtitle: const Text("压低频轰鸣, 台词更清楚",
                          style: TextStyle(fontSize: 11)),
                      value: _tune.dialogue,
                      activeColor: kJpRed,
                      onChanged: (v) async {
                        _tune.dialogue = v;
                        await _applyAudio();
                        setSheet(() {});
                      },
                    ),
                    _tuneSlider(
                      label: "音量",
                      value: _tune.volume.toDouble(),
                      min: 0,
                      max: 200,
                      valueText: "${_tune.volume}%",
                      onChanged: (v) async {
                        _tune.volume = v.round();
                        await _applyAudio();
                        setSheet(() {});
                      },
                    ),
                    if (_afFailed)
                      const Padding(
                        padding: EdgeInsets.only(top: 2),
                        child: Text("当前设备不支持音频滤镜, 上面两个音效开关不会生效",
                            style: TextStyle(
                                fontSize: 11, color: Color(0xFFB45309))),
                      ),
                    if (tracks.length > 1) ...[
                      const Divider(height: 22),
                      const Text("音轨",
                          style: TextStyle(
                              fontSize: 13.5, fontWeight: FontWeight.w900)),
                      for (final t in tracks)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            t.id == curId
                                ? Icons.radio_button_checked
                                : Icons.radio_button_off,
                            size: 16,
                            color: t.id == curId ? kJpRed : kMuted,
                          ),
                          title: Text(
                            (t.title ?? "").isNotEmpty
                                ? t.title!
                                : ((t.language ?? "").isNotEmpty
                                    ? _langLabel(t.language!)
                                    : "音轨 ${t.id}"),
                            style: const TextStyle(fontSize: 13),
                          ),
                          onTap: () async {
                            await _player.setAudioTrack(t);
                            setSheet(() {});
                          },
                        ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
    await _tune.save();
    if (mounted) setState(() {});
  }

  /// 画面弹层: 锐度 + 亮度/对比度/饱和度/伽马/色调 (对应电脑端「画质细调」)
  Future<void> _pictureSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(14))),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          Future<void> put(ValueChanged<PlayTuning> change) async {
            change(_tune);
            await _applyPicture();
            setSheet(() {});
          }

          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(ctx).size.height * 0.78),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Text("画面细调",
                            style: TextStyle(
                                fontSize: 15, fontWeight: FontWeight.w900)),
                        const Spacer(),
                        TextButton(
                          onPressed: () async {
                            _tune.resetPicture();
                            await _applyPicture();
                            setSheet(() {});
                          },
                          child: const Text("恢复默认",
                              style:
                                  TextStyle(fontSize: 12, color: kMuted)),
                        ),
                      ],
                    ),
                    Text(_tune.pictureSummary,
                        style: const TextStyle(fontSize: 11, color: kMuted)),
                    const SizedBox(height: 6),
                    _tuneSlider(
                      label: "锐度",
                      value: _tune.sharpen,
                      min: 0,
                      max: 2,
                      valueText: _tune.sharpen == 0
                          ? "关"
                          : _tune.sharpen.toStringAsFixed(1),
                      onChanged: (v) =>
                          put((t) => t.sharpen = double.parse(v.toStringAsFixed(1))),
                    ),
                    _tuneSlider(
                      label: "亮度",
                      value: _tune.brightness,
                      min: -50,
                      max: 50,
                      valueText: _tune.brightness.round().toString(),
                      onChanged: (v) => put((t) => t.brightness = v.roundToDouble()),
                    ),
                    _tuneSlider(
                      label: "对比度",
                      value: _tune.contrast,
                      min: -50,
                      max: 50,
                      valueText: _tune.contrast.round().toString(),
                      onChanged: (v) => put((t) => t.contrast = v.roundToDouble()),
                    ),
                    _tuneSlider(
                      label: "饱和度",
                      value: _tune.saturation,
                      min: -50,
                      max: 50,
                      valueText: _tune.saturation.round().toString(),
                      onChanged: (v) =>
                          put((t) => t.saturation = v.roundToDouble()),
                    ),
                    _tuneSlider(
                      label: "伽马",
                      value: _tune.gamma,
                      min: -50,
                      max: 50,
                      valueText: _tune.gamma.round().toString(),
                      onChanged: (v) => put((t) => t.gamma = v.roundToDouble()),
                    ),
                    _tuneSlider(
                      label: "色调",
                      value: _tune.hue,
                      min: -50,
                      max: 50,
                      valueText: _tune.hue.round().toString(),
                      onChanged: (v) => put((t) => t.hue = v.roundToDouble()),
                    ),
                    const Padding(
                      padding: EdgeInsets.only(top: 4),
                      child: Text("画面细调作用在渲染层, 与 Anime4K 超分可同时使用",
                          style: TextStyle(fontSize: 11, color: kMuted)),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
    await _tune.save();
    if (mounted) setState(() {});
  }

  /// 控件自动隐藏: 3.5 秒无操作后淡出, 单击画面再次唤出
  void _toggleControls() {
    setState(() => _controls = !_controls);
    if (_controls) _hideLater();
  }

  void _hideLater() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(milliseconds: 3500), () {
      if (mounted && _playing) setState(() => _controls = false);
    });
  }

  static String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, "0");
    final s = d.inSeconds.remainder(60).toString().padLeft(2, "0");
    return h > 0 ? "$h:$m:$s" : "$m:$s";
  }
  /// 下载当前集: 用已解析的直链; 还没解析过就现场解析一次再入队
  Future<void> _downloadCurrent() async {
    if (_sources.isEmpty) return;
    final s = _sources[_srcIdx];
    var url = s.url;
    if (url.isEmpty) {
      try {
        final r = await ApiClient.I.data("/api/anime/play", {
          "id": s.id,
          "line": s.line,
          "ep": s.ep,
        }) as Map<String, dynamic>;
        url = "${r["url"] ?? ""}";
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text("取播放地址失败: $e")));
        }
        return;
      }
    }
    if (url.isEmpty) return;
    await DownloadManager.I.enqueue(
      url: url,
      title: widget.title,
      ep: s.label,
    );
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text("已加入下载队列, 可在「下载」页查看进度")));
    }
  }

  /// 全屏: 横屏 + 隐藏系统栏; 退出时恢复竖屏与系统栏
  Future<void> _toggleFullscreen() async {
    final next = !_fullscreen;
    setState(() => _fullscreen = next);
    if (next) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
  }

  /// 切换画质档位: 立即重挂着色器, 不打断播放
  Future<void> _pickTier(ShaderTier t) async {
    setState(() => _tier = t);
    await ShaderTierConfig.save(t);
    // 档位同时管解码与缓冲: 切完立刻重新套用, 不用退出重进
    await _configureDecoder();
    await _configureCache();
    unawaited(_verifyDecoder());
    if (_srOn) await _applyAnime4K();
    if (mounted) setState(() {});
  }
}

/// 档位文案 (避免在 Widget 里重复拼字符串)
class ShaderTierLabels {
  ShaderTierLabels._();
  static String of(ShaderTier t) => ShaderTierConfig.labels[t] ?? "画质均衡";
}
