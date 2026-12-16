# Minecraft on macOS 1.26.66

发布于 2026-12-16

## 新增
- macOS 原生运行：Apple Silicon 上直接加载 Android ARM64 的 libminecraftpe.so（mcpelauncher linker + libc-shim，无虚拟机）
- Cocoa 窗口后端：NSWindow + NSView + CAMetalLayer，支持 Metal / ANGLE (OpenGL ES) 两种渲染后端
- FBO 合成器：把游戏自己的 FBO 纹理呈现到窗口
- 设置窗口（通用 / 数据 / 关于）与关于窗口
- 首次启动「使用统计」同意弹窗；使用统计默认关闭，状态存于 usage-stats.json
- 中英双语隐私政策（中国大陆版 / 国际版）
- 9 种界面语言：简体中文、繁體中文、English、日本語、Français、Deutsch、Русский、Español、Italiano
- 数据目录：~/Library/Application Support/MinecraftonmacOS/

## 下载与校验
- 分发资源：resource/1.26.66/
- 版本清单：version/index.json
