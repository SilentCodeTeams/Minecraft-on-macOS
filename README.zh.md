# Minecraft on macOS

> 在 Apple Silicon 上原生运行 Minecraft 基岩版。
> 不用虚拟机，不用 Google Play，不经过启动器登录界面。

**中文版**：本文件 · **English**: [README.md](README.md)

![Platform](https://img.shields.io/badge/platform-macOS%20arm64-lightgrey)
![Status](https://img.shields.io/badge/status-experimental-orange)
![License](https://img.shields.io/badge/license-GPL--3.0-blue)

本仓库包含让 Minecraft 基岩版（1.19.70 – 1.26.x）在 Apple Silicon 上原生运行的
构建系统与补丁，底层使用 [mcpelauncher](https://github.com/minecraft-linux/mcpelauncher-manifest)。

**仓库不含任何 Minecraft 游戏文件。** 下载见 [下载](#下载)。

---

## 这是什么

Minecraft 基岩版在 Android 上是原生的 ARM64 二进制（`libminecraftpe.so`）。
macOS 没有官方基岩版，但两个平台同为 ARM64、同为 ELF 加载模型，因此可以直接加载
Android 的二进制，只隔一层薄的兼容层 —— 没有模拟器，也没有虚拟机。

```
Minecraft 1.26.66（APK）
  ├─ lib/arm64-v8a/libminecraftpe.so     原生 ARM64 代码
  └─ assets/
        │
        ▼  mcpelauncher linker（bionic → macOS）
    libc-shim + 宿主符号转发
        │
        ▼  ANGLE（自行编译，开启 angle_enable_metal）
    OpenGL ES 3.0
        │
        ▼
    Cocoa 窗口后端（本仓库）
    NSWindow + NSView + CAMetalLayer
```

## 为什么不用其他方案

| | 本项目 | 虚拟机 | PlayCover | mcpelauncher-swift |
|---|---|---|---|---|
| ARM64 原生执行 | ✅ | ❌ 嵌套模拟 | ✅ | ✅ |
| 需要 Google Play 购买 | ❌ | — | ❌ | ✅ 必须 |
| 支持本地 APK | ✅ | — | ❌ 需 IPA | ❌ |
| macOS 窗口后端 | ✅ Cocoa + CAMetalLayer | — | UIKit 桥接 | ✅ |
| 源码开放 | ✅ | — | ✅ | ✅ |

## 状态

| 模块 | 状态 |
|---|---|
| ARM64 客户端编译 | 可用 |
| Cocoa 窗口后端 | 可用 |
| 自行编译 ANGLE（Metal） | 可用 |
| 游戏引擎启动（1.26.66） | 可用，已连上微软信令服务 |
| Metal 后端 + FBO 合成器呈现 | 可用（画面已上屏） |
| 窗口动态自适应 | 可用 |
| 手柄 / 音频 | 待接入 |

当前卡点在呈现层：OpenGL/CGL 后端渲染到离屏；Metal 后端在多线程上下文使用时崩溃。
详见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

## 下载

预编译版本发布于 **https://mc.silentstudio.cn/mac**

本仓库只提供源码、补丁与构建脚本。

## 从源码构建

```bash
brew install cmake ninja python3
./scripts/build-client.sh              # 拉取 + 打补丁 + 编译
./scripts/build-app.sh /path/to/game   # 生成 .app
./scripts/make-dmg.sh "Minecraft 1.26.66.app"
```

Linux (aarch64) 上 scripts/build-client.sh 会按平台自动转调 scripts/build-linux.sh（需 clang、GTK3、WebKit2GTK 4.1、libayatana-appindicator3-dev）。

获取 APK 与提取游戏数据：

```bash
./scripts/fetch-apk.sh                 # 输出操作说明
```

完整说明（含无 CIPD 时如何编译 ANGLE）见 [docs/BUILD.md](docs/BUILD.md)。

## 目录结构

```
cocoa-backend/     macOS 窗口后端（MIT），可复用于其他项目
patches/           对 mcpelauncher 的补丁（GPL-3.0）
scripts/           构建 / 打包脚本
docs/              架构与构建说明
```

## 法律说明

- Minecraft 是 Mojang Synergies AB 的商标。本仓库不分发任何游戏资源。
- `patches/` 为 GPL-3.0（继承自 mcpelauncher）。
- `cocoa-backend/` 为 MIT。
- ANGLE 为 BSD-3-Clause。

见 [LICENSE-NOTES.md](LICENSE-NOTES.md)。
