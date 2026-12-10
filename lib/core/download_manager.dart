import "dart:async";
import "dart:convert";
import "dart:io";

import "package:dio/dio.dart";
import "package:flutter/foundation.dart";

import "api_client.dart";
import "app_paths.dart";
import "local_store.dart";

/// 移动端下载任务
///
/// 电脑端是「后端在 PC 上下载」, 移动端没有后端, 所以这里自己下到应用私有目录:
/// - mp4 直链: 单文件流式落盘, 按字节显示进度
/// - m3u8: 逐个分片下载后顺序拼接成单个 .ts (mpv 可直接播放)
class DownloadJob {
  DownloadJob({
    required this.id,
    required this.title,
    required this.ep,
    required this.url,
    this.cover = "",
    this.status = "waiting",
    this.progress = 0,
    this.done = 0,
    this.total = 0,
    this.size = 0,
    this.file = "",
    this.error = "",
    this.silent = false,
  });

  final String id;
  final String title;
  final String ep;
  final String url;
  final String cover;
  String status; // waiting / downloading / done / error / cancel
  double progress; // 0-100
  int done; // 已完成分片
  int total; // 总分片
  int size; // 已下载字节
  String file; // 完成后的本地路径
  String error;

  /// 播放时自动预缓存的后 2 集 (不在「下载」列表里展示, 也不占用户手动任务)
  bool silent;

  bool get live => status == "waiting" || status == "downloading";

  Map<String, dynamic> toJson() => {
        "id": id,
        "title": title,
        "ep": ep,
        "url": url,
        "cover": cover,
        "status": status,
        "progress": progress,
        "done": done,
        "total": total,
        "size": size,
        "file": file,
        "error": error,
        "silent": silent,
      };

  static DownloadJob fromJson(Map<String, dynamic> j) => DownloadJob(
        id: "${j["id"] ?? ""}",
        title: "${j["title"] ?? ""}",
        ep: "${j["ep"] ?? ""}",
        url: "${j["url"] ?? ""}",
        cover: "${j["cover"] ?? ""}",
        status: "${j["status"] ?? "waiting"}",
        progress: ((j["progress"] as num?) ?? 0).toDouble(),
        done: (j["done"] as num?)?.toInt() ?? 0,
        total: (j["total"] as num?)?.toInt() ?? 0,
        size: (j["size"] as num?)?.toInt() ?? 0,
        file: "${j["file"] ?? ""}",
        error: "${j["error"] ?? ""}",
        silent: j["silent"] == true,
      );
}

/// 下载队列单例: 串行执行, 页面通过 AnimatedBuilder 监听进度
class DownloadManager extends ChangeNotifier {
  DownloadManager._();
  static final DownloadManager I = DownloadManager._();

  static const _key = "dl_jobs";

  final List<DownloadJob> jobs = [];
  final Map<String, CancelToken> _tokens = {};
  bool _pumping = false;
  Directory? _dir;

  Future<Directory> dir() async {
    if (_dir != null) return _dir!;
    final base = await AppPaths.dataDir();
    final d = Directory("${base.path}${Platform.pathSeparator}downloads");
    if (!d.existsSync()) d.createSync(recursive: true);
    return _dir = d;
  }

  /// 启动时读回上次的队列; 上次没下完的任务标记为中断 (进程已退出)
  /// 只会真正执行一次: 下载页可能在下载进行中被首次打开, 不能把正在跑的任务覆盖掉
  bool _loaded = false;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final rows = await LocalStore.readList(_key);
    if (jobs.isNotEmpty) return; // 已有内存队列 (本进程先入队再进下载页)
    jobs.addAll(rows.map(DownloadJob.fromJson));
    var dirty = false;
    for (final j in jobs) {
      if (j.live && !_tokens.containsKey(j.id)) {
        j.status = "error";
        j.error = "任务已中断, 可重新下载";
        dirty = true;
      }
    }
    _loaded = true;
    if (dirty) await _persist();
    notifyListeners();
  }

  Future<void> _persist() =>
      LocalStore.writeList(_key, [for (final j in jobs) j.toJson()]);

  /// 加入队列 (同一条目已在队列中则忽略)
  Future<void> enqueue({
    required String url,
    required String title,
    required String ep,
    String cover = "",
    bool silent = false,
  }) async {
    if (url.isEmpty) return;
    final id = "${title}_$ep";
    if (jobs.any((j) => j.id == id && j.live)) return;
    // 已下好的同一集不再重复入队
    if (jobs.any((j) => j.id == id && j.status == "done" && j.file.isNotEmpty)) {
      return;
    }
    jobs.insert(
      0,
      DownloadJob(
          id: id, title: title, ep: ep, url: url, cover: cover, silent: silent),
    );
    await _persist();
    notifyListeners();
    unawaited(_pump());
  }

  /// 已下好的本地文件 (播放前一集时自动预缓存的那两集就靠它秒开)
  String? localFileOf(String title, String ep) {
    final id = "${title}_$ep";
    for (final j in jobs) {
      if (j.id == id && j.status == "done" && j.file.isNotEmpty) {
        return j.file;
      }
    }
    return null;
  }

  /// 预缓存任务只保留最近 [keep] 集, 超出删文件并移出队列 (省磁盘)
  Future<void> trimPrefetch({int keep = 6}) async {
    final done = [
      for (final j in jobs)
        if (j.silent && j.status == "done") j
    ];
    if (done.length <= keep) return;
    for (final j in done.sublist(keep)) {
      await remove(j.id, deleteFile: true);
    }
  }

  Future<void> cancel(String id) async {
    _tokens[id]?.cancel("用户取消");
    final j = _first(id);
    if (j == null) return;
    j.status = "cancel";
    j.error = "";
    await _persist();
    notifyListeners();
  }

  /// 从列表移除 (可选连同文件一起删)
  Future<void> remove(String id, {bool deleteFile = false}) async {
    _tokens[id]?.cancel("用户删除");
    final j = _first(id);
    if (j == null) return;
    if (deleteFile && j.file.isNotEmpty) {
      try {
        final f = File(j.file);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
    jobs.removeWhere((e) => e.id == id);
    await _persist();
    notifyListeners();
  }

  /// 直接删除某个已落盘文件 (连同引用它的完成记录一起清掉)
  Future<void> deleteFileAt(String path) async {
    if (path.isEmpty) return;
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
    jobs.removeWhere((j) => j.file == path && j.status == "done");
    await _persist();
    notifyListeners();
  }

  DownloadJob? _first(String id) {
    for (final j in jobs) {
      if (j.id == id) return j;
    }
    return null;
  }

  /// 队列泵: 一次只下一个, 避免抢带宽把正在播放的视频卡住
  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (true) {
        DownloadJob? next;
        for (final j in jobs.reversed) {
          if (j.status == "waiting") {
            next = j;
            break;
          }
        }
        if (next == null) break;
        await _run(next);
      }
    } finally {
      _pumping = false;
    }
  }

  Future<void> _run(DownloadJob j) async {
    final token = CancelToken();
    _tokens[j.id] = token;
    j.status = "downloading";
    j.progress = 0;
    j.done = 0;
    j.total = 0;
    j.size = 0;
    j.error = "";
    notifyListeners();
    try {
      final d = await dir();
      final safe = _safeName("${j.title}_${j.ep}");
      if (j.url.toLowerCase().contains(".m3u8")) {
        j.file = "${d.path}${Platform.pathSeparator}$safe.ts";
        await _downloadHls(j, token);
      } else {
        final ext = j.url.toLowerCase().contains(".mp4") ? "mp4" : "video";
        j.file = "${d.path}${Platform.pathSeparator}$safe.$ext";
        await _downloadFile(j.url, j.file, j, token);
      }
      j.status = "done";
      j.progress = 100;
      // 明显不正常的体积 (大概率下到的是错误页/占位文件) 直接判失败, 别让用户以为下好了
      final len = File(j.file).existsSync() ? File(j.file).lengthSync() : 0;
      if (len < 200 * 1024) {
        throw Exception("下载内容异常 (${(len / 1024).round()} KB), 该线路可能限制下载");
      }
      j.size = len;
    } on _Cancelled {
      j.status = "cancel";
    } catch (e) {
      j.status = "error";
      j.error = "$e";
      // 失败就清掉半成品, 不留一个打不开的残文件在「已下载」里
      try {
        if (j.file.isNotEmpty) {
          final f = File(j.file);
          if (f.existsSync()) f.deleteSync();
        }
      } catch (_) {}
    } finally {
      _tokens.remove(j.id);
      await _persist();
      notifyListeners();
    }
  }

  /// 单文件下载 (mp4 等)
  Future<void> _downloadFile(
      String url, String path, DownloadJob j, CancelToken token) async {
    await ApiClient.I.dio.download(
      url,
      path,
      cancelToken: token,
      deleteOnError: true,
      options: Options(responseType: ResponseType.stream),
      onReceiveProgress: (recv, total) {
        j.size = recv;
        if (total > 0) {
          j.progress = recv * 100 / total;
        } else if (j.total == 0) {
          // 服务端不给总长度时按 10MB/秒 估个大概, 只做视觉反馈
          j.progress = (j.progress + 0.5).clamp(0, 99);
        }
        notifyListeners();
      },
    );
  }

  /// HLS 分片下载后顺序拼接 (加密流不支持, 直接报错提示)
  Future<void> _downloadHls(DownloadJob j, CancelToken token) async {
    var url = j.url;
    var text = await _playlist(url, token);

    // 主播放列表 (master) 里只有各码率的子列表, 要先跳到清晰度最高的那一路
    for (var depth = 0; depth < 3; depth++) {
      if (!text.contains("#EXT-X-STREAM-INF")) break;
      final variant = _firstVariant(text, url);
      if (variant == null) break;
      url = variant;
      text = await _playlist(url, token);
    }

    if (text.contains("#EXT-X-KEY") && text.contains("METHOD=AES-128")) {
      throw Exception("该线路为 AES-128 加密流, 移动端暂不支持下载");
    }
    final uri = Uri.parse(url);
    final segs = <String>[];
    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith("#")) continue;
      segs.add(uri.resolve(line).toString());
    }
    if (segs.isEmpty) throw Exception("播放列表为空, 无法下载");
    j.total = segs.length;
    final sink = File(j.file).openWrite();
    try {
      for (var i = 0; i < segs.length; i++) {
        if (token.isCancelled) throw _Cancelled();
        final r = await ApiClient.I.dio.get<List<int>>(
          segs[i],
          cancelToken: token,
          options: Options(responseType: ResponseType.bytes),
        );
        final bytes = r.data ?? const <int>[];
        sink.add(bytes);
        j.size += bytes.length;
        j.done = i + 1;
        j.progress = j.done * 100 / segs.length;
        notifyListeners();
      }
    } finally {
      await sink.flush();
      await sink.close();
    }
  }

  /// 取一份播放列表文本
  Future<String> _playlist(String url, CancelToken token) async =>
      (await ApiClient.I.dio.get<String>(
        url,
        cancelToken: token,
        options: Options(responseType: ResponseType.plain),
      ))
          .data ??
      "";

  /// 从主播放列表里挑码率最高的一路子列表地址
  String? _firstVariant(String text, String baseUrl) {
    final lines = const LineSplitter().convert(text);
    String? best;
    var bestBw = -1;
    for (var i = 0; i < lines.length - 1; i++) {
      final line = lines[i].trim();
      if (!line.startsWith("#EXT-X-STREAM-INF")) continue;
      final bw = int.tryParse(
              RegExp(r"BANDWIDTH=(\d+)").firstMatch(line)?.group(1) ?? "") ??
          -1;
      // 紧跟其后的第一条非注释行就是子列表地址
      for (var k = i + 1; k < lines.length; k++) {
        final u = lines[k].trim();
        if (u.isEmpty || u.startsWith("#")) continue;
        if (bw > bestBw) {
          bestBw = bw;
          best = Uri.parse(baseUrl).resolve(u).toString();
        }
        break;
      }
    }
    return best;
  }

  /// 已下载文件 (按修改时间倒序), 供下载页列表使用
  Future<List<Map<String, dynamic>>> listFiles() async {
    final d = await dir();
    if (!d.existsSync()) return [];
    final rows = <Map<String, dynamic>>[];
    for (final e in d.listSync()) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.last;
      if (name.startsWith(".")) continue;
      try {
        rows.add({
          "name": name,
          "path": e.path,
          "size": e.lengthSync(),
          "mtime": e.lastModifiedSync().millisecondsSinceEpoch,
        });
      } catch (_) {}
    }
    rows.sort((a, b) => (b["mtime"] as int).compareTo(a["mtime"] as int));
    return rows;
  }

  static String _safeName(String s) {
    final t = s.replaceAll(RegExp(r'[\\/:*?"<>|]'), "_").trim();
    return t.isEmpty ? "video" : t;
  }
}

class _Cancelled implements Exception {
  @override
  String toString() => "已取消";
}