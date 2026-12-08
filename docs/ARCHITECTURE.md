# 架构

```
Minecraft 1.26.66 (APK)
  ├─ lib/arm64-v8a/libminecraftpe.so   ← 原生 C++，ARM64 ELF
  └─ assets/
        ↓ mcpelauncher linker（bionic → macOS 翻译层）
  libc-shim + 符号转发
        ↓
  ANGLE (libEGL/libGLESv2)        ← OpenGL ES 3.0 → Metal / CGL
        ↓
  Cocoa 窗口后端（本仓库）
  NSWindow + NSView + CAMetalLayer
```

## 为什么必须是 APK

| 平台 | 本体格式 | macOS 能加载？ |
|---|---|---|
| Windows | `Minecraft.Windows.exe`（PE + UWP） | ❌ |
| iOS | `.dylib`（FairPlay 加密） | ❌ |
| Android | `libminecraftpe.so`（ARM64 ELF） | ✅ |
| macOS | 不存在 | — |

## 呈现路径（当前难点）

| 路径 | 结果 |
|---|---|
| OpenGL/CGL 离屏 | 渲染正常但不上屏（swap 前后读回都是黑） |
| Metal → CAMetalLayer | 直绘零拷贝，但当前预编译 ANGLE 会崩 |
| IOSurface client buffer | `EGL_BAD_MATCH`（Edge 版 ANGLE 不支持） |
| CPU 回读 | 可用但每帧强制 GPU/CPU 同步，已否决 |

**结论**：必须自己编译带 `angle_enable_metal` 的 ANGLE。
