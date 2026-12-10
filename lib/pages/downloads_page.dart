import "dart:async";

import "package:flutter/material.dart";

import "../core/download_manager.dart";
import "../widgets/manga_ui.dart";
import "player_page.dart";

/// 下载版块 (移动端本地下载)
///
/// 电脑端是后端在 PC 上下载, 移动端没有后端, 所以改为本机直接下载:
/// - 队列串行执行, 一次只下一个, 不抢正在播放的带宽
/// - mp4 直链按字节显示进度; m3u8 分片下完拼接成单个 .ts
/// - 文件存在应用私有目录, 点开即可离线播放
class DownloadsPage extends StatefulWidget {
  const DownloadsPage({super.key});

  @override
  State<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends State<DownloadsPage> {
  static const _statusLabel = {
    "waiting": "排队中",
    "downloading": "下载中",
    "done": "已完成",
    "error": "失败",
    "cancel": "已取消",
  };

  List<Map<String, dynamic>> _files = [];
  bool _firstLoad = true;

  @override
  void initState() {
    super.initState();
    unawaited(_init());
  }

  Future<void> _init() async {
    await DownloadManager.I.load();
    await _refreshFiles();
    if (mounted) setState(() => _firstLoad = false);
  }

  Future<void> _refreshFiles() async {
    final rows = await DownloadManager.I.listFiles();
    if (mounted) setState(() => _files = rows);
  }

  static String fmtSize(num b) {
    final n = b.toDouble();
    if (n >= 1073741824) return "${(n / 1073741824).toStringAsFixed(2)} GB";
    if (n >= 1048576) return "${(n / 1048576).toStringAsFixed(1)} MB";
    return "${(n / 1024).round().clamp(1, 1 << 30)} KB";
  }

  void _play(Map<String, dynamic> f) {
    final name = "${f["name"] ?? ""}";
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PlayerPage(url: "${f["path"] ?? ""}", title: name),
    ));
  }

  Future<void> _delete(Map<String, dynamic> f) async {
    await DownloadManager.I.deleteFileAt("${f["path"] ?? ""}");
    await _refreshFiles();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: DownloadManager.I,
      builder: (context, _) {
        final jobs = [
          for (final j in DownloadManager.I.jobs)
            if (!j.silent) j
        ];
        return RefreshIndicator(
          onRefresh: _refreshFiles,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 18, 16, 32),
            children: [
              Row(
                children: [
                  const Text("⬇ 下载管理",
                      style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
                  const Spacer(),
                  ToolBtn("🔄 刷新", onTap: _refreshFiles),
                ],
              ),
              const SizedBox(height: 8),
              const Text(
                "保存位置: 应用私有目录 downloads (卸载应用会一并清除)",
                style: TextStyle(fontSize: 12, color: kMuted),
              ),
              const SizedBox(height: 16),
              if (_firstLoad)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 28),
                  child: Center(child: CircularProgressIndicator(color: kJpRed)),
                )
              else if (jobs.isEmpty)
                const EmptyView("暂无下载任务, 在播放页点「下载本集」即可", icon: "⬇")
              else
                for (final j in jobs)
                  _jobCard(j),
              const SizedBox(height: 24),
              const Text("📁 已下载文件",
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900)),
              const SizedBox(height: 12),
              if (_files.isEmpty)
                const EmptyView("还没有已完成的文件")
              else
                for (final f in _files) _fileRow(f),
            ],
          ),
        );
      },
    );
  }

  Widget _jobCard(DownloadJob j) {
    final label = _statusLabel[j.status] ?? j.status;
    final progress = j.progress.clamp(0, 100).toDouble();

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: mangaBox(radius: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text.rich(
                  TextSpan(children: [
                    TextSpan(text: "📺 ${j.title} "),
                    TextSpan(
                      text: j.ep,
                      style: const TextStyle(
                          color: kMuted, fontWeight: FontWeight.w500),
                    ),
                  ]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: j.status == "done"
                      ? const Color(0xFF1F9D55)
                      : j.status == "error"
                          ? kJpRed
                          : kInk,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  j.live ? "$label ${progress.toStringAsFixed(0)}%" : label,
                  style: const TextStyle(
                      fontSize: 11, color: Colors.white, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          if (j.live) ...[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: (progress / 100).clamp(0.02, 1.0),
                minHeight: 7,
                backgroundColor: const Color(0xFFE8E5DF),
                valueColor: const AlwaysStoppedAnimation(kJpRed),
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Text(
                  j.total > 0 ? "分片 ${j.done}/${j.total}" : "准备中...",
                  style: const TextStyle(fontSize: 11.5, color: kMuted),
                ),
                const Spacer(),
                Text(fmtSize(j.size),
                    style: const TextStyle(fontSize: 11.5, color: kMuted)),
              ],
            ),
            const SizedBox(height: 8),
            ToolBtn("✕ 取消", onTap: () => DownloadManager.I.cancel(j.id)),
          ],
          if (j.status == "error") ...[
            const SizedBox(height: 8),
            Text("⚠️ ${j.error}",
                style: const TextStyle(fontSize: 12, color: kJpRed)),
          ],
          if (j.status == "done")
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                children: [
                  ToolBtn(
                    "▶ 播放",
                    onTap: () => _play({"path": j.file, "name": j.title}),
                  ),
                  const SizedBox(width: 8),
                  ToolBtn(
                    "🗑 删除",
                    onTap: () async {
                      await DownloadManager.I.remove(j.id, deleteFile: true);
                      await _refreshFiles();
                    },
                  ),
                ],
              ),
            ),
          if (j.status == "cancel" || j.status == "error")
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: ToolBtn(
                "🗑 移除",
                onTap: () => DownloadManager.I.remove(j.id),
              ),
            ),
        ],
      ),
    );
  }

  Widget _fileRow(Map<String, dynamic> f) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: mangaBox(radius: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text("📄 ${f["name"] ?? ""}",
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12.5)),
                const SizedBox(height: 2),
                Text(fmtSize((f["size"] as num?) ?? 0),
                    style: const TextStyle(fontSize: 11.5, color: kMuted)),
              ],
            ),
          ),
          IconButton(
            tooltip: "播放",
            onPressed: () => _play(f),
            icon: const Icon(Icons.play_circle_outline, size: 22),
          ),
          IconButton(
            tooltip: "删除",
            onPressed: () => _delete(f),
            icon: const Icon(Icons.delete_outline, size: 20),
          ),
        ],
      ),
    );
  }
}