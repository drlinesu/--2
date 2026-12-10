import "local_store.dart";

/// 观看进度 + 观看历史 (本机)
///
/// • 进度表 "progress": 按「番剧 id | 线路 | 集」一条, 播放页进入后自动续播
/// • 历史表 "hist":     按番剧 id 一条, 只留最近看的那一集, 供「我的 / 首页」续看
///
/// 两表都写在本机, 与电脑端互不影响; 播放页每 8 秒刷一次进度,
/// 退出 / 暂停 / 切集时再强制落一次, 避免杀进程丢进度。
class WatchProgress {
  WatchProgress._();

  static const progressKey = "progress";
  static const historyKey = "hist";

  static String keyOf(String id, String line, String ep) => "$id|$line|$ep";

  /// 取某一集的上次进度 (没有则 null)
  static Future<Map<String, dynamic>?> of(
      String id, String line, String ep) async {
    if (id.isEmpty || line.isEmpty || ep.isEmpty) return null;
    final k = keyOf(id, line, ep);
    for (final r in await LocalStore.readList(progressKey)) {
      if ("${r["key"]}" == k) return r;
    }
    return null;
  }

  /// 取某部番最近一次观看进度 (换线路/换集都能命中)
  static Future<Map<String, dynamic>?> latest(String id) async {
    if (id.isEmpty) return null;
    for (final r in await LocalStore.readList(progressKey)) {
      if ("${r["id"]}" == id) return r;
    }
    return null;
  }

  /// 最近观看列表 (首页「继续观看」横排)
  static Future<List<Map<String, dynamic>>> recent({int limit = 12}) async {
    final rows = await LocalStore.readList(historyKey);
    return rows
        .where((e) => "${e["id"]}".isNotEmpty)
        .take(limit)
        .toList();
  }

  /// 写入一条进度, 同时把历史里同一部番顶到最前面
  static Future<void> save({
    required String id,
    required String line,
    required String ep,
    required String title,
    required String cover,
    required String epName,
    required int pos,
    required int dur,
  }) async {
    if (id.isEmpty || line.isEmpty || ep.isEmpty) return;
    if (pos <= 0) return;
    final ts = DateTime.now().millisecondsSinceEpoch;
    final key = keyOf(id, line, ep);
    final row = <String, dynamic>{
      "key": key,
      "id": id,
      "line": line,
      "ep": ep,
      "epName": epName,
      "title": title,
      "cover": cover,
      "pos": pos,
      "dur": dur,
      "ts": ts,
    };
    final rows = await LocalStore.readList(progressKey);
    await LocalStore.writeList(
      progressKey,
      [row, ...rows.where((e) => "${e["key"]}" != key)].take(100).toList(),
    );

    final hist = await LocalStore.readList(historyKey);
    final hrow = <String, dynamic>{
      "id": id,
      "title": title,
      "cover": cover,
      "line": line,
      "ep": ep,
      "epName": epName,
      "pos": pos,
      "dur": dur,
      "ts": ts,
    };
    await LocalStore.writeList(
      historyKey,
      [hrow, ...hist.where((e) => "${e["id"]}" != id)].take(60).toList(),
    );
  }

  /// 只记历史不记进度 (刚点播放、还没看够 5 秒时用)
  static Future<void> touchHistory({
    required String id,
    required String line,
    required String ep,
    required String title,
    required String cover,
    required String epName,
  }) async {
    if (id.isEmpty) return;
    final hist = await LocalStore.readList(historyKey);
    // 同一集重新进入时保留已有进度, 避免把「已看 12:34」冲成 0
    Map<String, dynamic>? prev;
    for (final e in hist) {
      if ("${e["id"]}" == id) {
        prev = e;
        break;
      }
    }
    final sameEp =
        prev != null && "${prev["line"]}" == line && "${prev["ep"]}" == ep;
    final hrow = <String, dynamic>{
      "id": id,
      "title": title,
      "cover": cover,
      "line": line,
      "ep": ep,
      "epName": epName,
      "pos": sameEp ? (prev["pos"] ?? 0) : 0,
      "dur": sameEp ? (prev["dur"] ?? 0) : 0,
      "ts": DateTime.now().millisecondsSinceEpoch,
    };
    await LocalStore.writeList(
      historyKey,
      [hrow, ...hist.where((e) => "${e["id"]}" != id)].take(60).toList(),
    );
  }

  /// 时间显示: 12:34 / 1:02:03
  static String fmt(int seconds) {
    final d = Duration(seconds: seconds < 0 ? 0 : seconds);
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, "0");
    final s = d.inSeconds.remainder(60).toString().padLeft(2, "0");
    return h > 0 ? "$h:$m:$s" : "$m:$s";
  }
}