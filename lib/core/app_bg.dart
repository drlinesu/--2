import "dart:ui" show ImageFilter;

import "package:flutter/material.dart";

import "local_store.dart";

/// App 背景插画: 从插画画廊「设为背景」后, 铺在首页/插画等主页面之后
/// 对应网页版 localStorage 的 cy_bg_url, 移动端存在应用私有目录
class AppBg {
  AppBg._();

  static const _key = "app_bg_url";

  /// 当前背景图 URL, 空串 = 默认米色背景
  static final ValueNotifier<String> url = ValueNotifier<String>("");

  static Future<void> load() async {
    final v = await LocalStore.readString(_key);
    if (v.isNotEmpty) url.value = v;
  }

  static Future<void> set(String u) async {
    url.value = u;
    await LocalStore.writeString(_key, u);
  }

  static Future<void> clear() async {
    url.value = "";
    await LocalStore.writeString(_key, "");
  }
}

/// 全屏背景层: 插画 + 模糊 + 米色蒙版, 保证前景文字依然清晰
class AppBgView extends StatelessWidget {
  const AppBgView({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: AppBg.url,
      builder: (context, u, _) {
        if (u.isEmpty) return const ColoredBox(color: Color(0xFFF4F2EE));
        return Stack(
          fit: StackFit.expand,
          children: [
            // 放大一点再模糊, 避免四周出现透明虚边
            Transform.scale(
              scale: 1.18,
              child: ImageFiltered(
                imageFilter: ImageFilter.blur(sigmaX: 10, sigmaY: 10, tileMode: TileMode.decal),
                child: Image.network(
                  u,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (_, __, ___) => const ColoredBox(color: Color(0xFFF4F2EE)),
                  frameBuilder: (c, child, frame, sync) => AnimatedOpacity(
                    duration: const Duration(milliseconds: 360),
                    opacity: sync || frame != null ? 1 : 0,
                    child: child,
                  ),
                ),
              ),
            ),
            const ColoredBox(color: Color(0xC8F4F2EE)),
          ],
        );
      },
    );
  }
}