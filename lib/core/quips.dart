/// 文案库: 加载吐槽 / 分区吐槽 / 单番吐槽
///
/// 这个文件刻意写成"人和 AI 都能直接读懂"的形式:
///   - 每条文案都是独立、完整、语义自洽的句子, 不依赖上下文
///   - 列表按用途分组, 追加即可生效, 不需要改任何调用方
///   - 占位符只有 {t} (番剧名) 和 {n} (数量), 含义写在对应字段的注释里
/// 后续接插件 / 开源给 AI 二次开发时, 改这里就能换掉全应用的口吻。
library;

class Quips {
  Quips._();

  /// 启动与列表加载时的吐槽 (弹幕口吻, 长度尽量 <= 24 字, 避免换行)
  static const List<String> loading = [
    "前方高能：正在把 5 个片源对齐到同一条时间线…",
    "正在呼叫次元壁，请稍候，信号有点穿越…",
    "别急，进度条也在努力追番。",
    "此页面正在缓冲，弹幕已经先到了。",
    "正在从异世界搬运这一季的新番…",
    "OP 还没唱完，等一下下就好。",
    "正在偷偷加载，不会让你看到黑屏的。",
  ];

  /// 首页各分区的吐槽副标题
  static const Map<String, String> sections = {
    "本季新番": "按周一~周日排好队，别再问“今天更新啥”了",
    "最近更新": "刚出锅的那几部，趁热看",
    "编辑精选": "不是算法推的，是有人真的看过",
    "年度评分榜": "评分是别人的，眼泪是自己的",
    "高分推荐": "口碑这东西，骗不了追番十年的人",
    "热门弹幕": "弹幕比剧情还会演",
  };

  /// 单部番的吐槽模板, {t} = 番名
  ///
  /// 先按片名关键词匹配 (季数 / 剧场版 / 国漫 …), 匹配不到再用通用模板;
  /// 同一部番永远得到同一句话 (按片名哈希取值), 不会刷新一次换一句。
  static const Map<String, List<String>> byKeyword = {
    "剧场版": [
      "《{t}》剧场版：两个小时，够你把眼泪一次性还清。",
      "《{t}》：电影院灯亮起时，别急着走，片尾还有。",
    ],
    "最终季": [
      "《{t}》：最终季了，你的心理准备做好了吗？",
      "《{t}》最终季——追了这么多年，说散就散。",
    ],
    "第二季": [
      "《{t}》：第二季了，前面忘了就当场回忆，别暂停。",
      "《{t}》：第一季的坑，这一季总该填一个了吧。",
    ],
    "第三季": [
      "《{t}》：能追到第三季的，都是自己人。",
    ],
    "国漫": [
      "《{t}》：国漫的进步，是一帧一帧熬出来的。",
    ],
    "OVA": [
      "《{t}》OVA：正片没看够的人，才会点进来。",
    ],
  };

  static const List<String> generic = [
    "《{t}》：点开的这一刻，今晚的睡眠已经不归你管了。",
    "《{t}》：别问好不好看，问就是“再看一集就睡”。",
    "《{t}》：建议备好纸巾，或者至少备好弹幕。",
    "《{t}》：进度条是这世界上最残忍的计时器。",
    "《{t}》：看完记得回来，这里永远给你留一条弹幕。",
    "《{t}》：有些番不用推荐，名字本身就是理由。",
    "《{t}》：这一次，换你在屏幕外替他们着急。",
    "《{t}》：片头曲一响，DNA 就开始动了。",
  ];

  /// 播放页缓冲 / 切线路时的吐槽
  static const List<String> buffering = [
    "缓冲中：线路正在系安全带…",
    "卡了一下，就当是演出效果。",
    "正在换一条更顺的路，马上回来。",
    "弹幕先飘着，画面随后就到。",
  ];

  static String pick(List<String> list, int seed) {
    if (list.isEmpty) return "";
    final i = seed.abs() % list.length;
    return list[i];
  }

  /// 加载类吐槽: 每次按时间取, 同一秒内稳定
  static String loadingNow() =>
      pick(loading, DateTime.now().millisecondsSinceEpoch ~/ 1000);

  static String bufferingNow() =>
      pick(buffering, DateTime.now().millisecondsSinceEpoch ~/ 3000);

  /// 分区副标题
  static String sectionOf(String name) => sections[name] ?? "";

  /// 单部番的吐槽: 先关键词, 再通用; 同一片名结果固定
  static String ofAnime(String title) {
    final t = title.trim();
    if (t.isEmpty) return "";
    for (final e in byKeyword.entries) {
      if (t.contains(e.key)) {
        return pick(e.value, _hash(t + e.key)).replaceAll("{t}", t);
      }
    }
    return pick(generic, _hash(t)).replaceAll("{t}", t);
  }

  static int _hash(String s) {
    var h = 0;
    for (final c in s.codeUnits) {
      h = (h * 31 + c) & 0x7fffffff;
    }
    return h;
  }
}