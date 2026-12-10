import "dart:io";

import "package:path_provider/path_provider.dart";

/// 移动端应用数据目录。
/// 电脑端用的是 %APPDATA%\chao_yue_ci_yuan, Android 没有该变量,
/// 因此统一走 path_provider 的应用私有目录 (卸载即清理)。
class AppPaths {
  AppPaths._();

  static Directory? _cached;

  static Future<Directory> dataDir() async {
    final hit = _cached;
    if (hit != null) return hit;
    final base = await getApplicationSupportDirectory();
    final dir = Directory("${base.path}${Platform.pathSeparator}chao_yue_ci_yuan");
    if (!dir.existsSync()) dir.createSync(recursive: true);
    _cached = dir;
    return dir;
  }
}