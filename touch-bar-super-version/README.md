# Touch Bar Super Version (`TouchBarLyrics`)

面向 macOS（支持 macOS 26 Tahoe / Intel MacBook Pro）的原生全宽彩色流光 Touch Bar 实时歌词与媒体控制条。

## 核心设计

1. **黄金比例布局（1/3 原生控制 + 2/3 彩色流光歌词）**
   - **左侧约 1/3**：macOS 原生 `NSTouchBarItem` 胶囊按钮与苹果矢量模板图标——Home（退回默认 Touch Bar）、音量 − / +（AppleScript 零权限调节）、上一首 / 播放暂停 / 下一首（`MediaRemoteAdapter serve` 零权限持久通道）。
   - **右侧约 2/3**：全宽模态渲染（`placement: 1` 隐藏无关右侧 Control Strip），包含当前歌曲圆角专辑封面、3 根彩色跳动迷你音波柱、动态流光渐变背景、30fps 霓虹卡拉OK逐字扫光本句、`▸` 下一句预告以及贴底彩色流光进度条。
2. **按当前播放软件精准直连自家歌词（防串台）**
   - **汽水音乐 (`com.soda.music`)**：优先通过 macOS 官方辅助功能 API（`AXUIElement` + 66ms 防重入轮询）直读汽水音乐 `lyrics-view` 当前高亮句与下一句，解决抖音/汽水独家翻唱版外部曲库无词或节奏偏差问题。
   - **QQ 音乐 (`com.tencent.QQMusicMac`)**：直连 QQ 音乐官方接口（`smartbox_new` + `fcg_query_lyric_new`），零误差对齐时间轴。
   - **其他播放器**：按当前活跃 `bundleIdentifier` 自动路由，切歌/切软件立即清理旧状态。
3. **无头极简与外部控制接口**
   - 不占顶部菜单栏图标，通过 `DistributedNotificationCenter` 接收外部指令：
     - `com.qingsong.touchbarlyrics.present`：呼出 Touch Bar
     - `com.qingsong.touchbarlyrics.fontsize`：即时切换字号（`16 / 18 / 20 / 22`）
     - `com.qingsong.touchbarlyrics.theme`：即时切换 4 套配色（`artwork` 随封面 / `aurora` 极光 / `sunset` 日落 / `sakura` 樱粉）
   - 实时状态自检输出：`/tmp/touchbar_lyrics_status.json`。

## 文件结构

- [src/Bridge.h](src/Bridge.h)：`DFRFoundation` / `NSTouchBar` 系统模态私有声明
- [src/main.swift](src/main.swift)：完整主程序（MediaRemoteAdapter 双通道、汽水原生直连、QQ/酷狗/网易云/LRCLIB 引擎、30fps 卡拉OK渲染）
- [build.sh](build.sh)：一键编译与签名脚本

## 本机部署产物

- 应用本体：`/Applications/TouchBarLyrics.app`
- 开机自启：`~/Library/LaunchAgents/com.qingsong.TouchBarLyrics.plist`（`RunAtLoad = true`）
