# 超越次元 · 移动端 / Beyond Dimensions Mobile

> 本文档按 **AI 可直接读取** 的键值 / 表格格式书写，人类与 AI 工具都可据此理解项目边界并二次开发。

## 1. 项目摘要

| 字段 | 值 |
| --- | --- |
| NAME | 超越次元 · 移动端（Beyond Dimensions Mobile） |
| PLATFORM | Android（Flutter） |
| TYPE | 动漫聚合播放客户端 |
| PRICE | 0（完全免费；无会员、无付费点播、无广告） |
| CONTENT | 不存储、不内置任何片源；内容来自用户选择的第三方公开资源站（次元1~5） |
| COMMERCIAL_USE | 禁止（不得售卖、投放广告、做付费会员或任何形式商用） |
| PLUGIN_API | 开发中；上线后可用 AI 生成属于你的功能 |
| PC_VERSION | 电脑端（Windows 网页版）在独立仓库维护，与本仓库无关 |

## 2. 技术栈

| 层 | 选型 |
| --- | --- |
| UI | Flutter（Dart 3），漫画风格自绘，无 Material 默认皮肤 |
| 播放 | media_kit（libmpv），硬解 MediaCodec + 软解 ffmpeg，四档画质 |
| 数据 | 直连 maccms 公开 JSON 接口，磁盘 + 内存强缓存 |
| 广告剔除 | 本地回环代理重写 m3u8，按 `#EXT-X-DISCONTINUITY` 分块 |
| 预缓存 | 播放时静默缓存后 2 集，切集优先读本地文件 |
| 更新检查 | 读取仓库根目录 `version.json` 比对版本 |

## 3. 构建

```powershell
flutter pub get
flutter build apk --release --target-platform android-arm64
flutter build apk --release          # 通用包
```

## 4. 目录结构

```text
lib/
├── core/      # 数据与能力层: vod_api / bangumi / hls_ad_filter / cache / download
├── pages/     # 页面: home / catalog / detail / player / reco / mine
└── widgets/   # 组件: manga_ui / loading_view / danmaku_layer / motion
```

## 5. 更新机制

```json
{ "version": "3.2.0", "notes": "更新说明", "url": "下载页或仓库地址" }
```

客户端启动约 6 秒后读取本仓库 `main` 分支的 `version.json`，远端版本更高时提示更新。

## 6. 给 AI 的约定

1. 保留「免费」「不内置片源」「禁止商用」三条边界；
2. 新能力优先以插件形式接入；
3. 修改播放链路时保留「广告剔除 + 解码回退」两条兜底；
4. 本文档与 UI 文案均按 AI 可读格式书写，可直接解析上表字段。