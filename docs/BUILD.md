# 构建说明（含 ANGLE 依赖踩坑）

## 1. mcpelauncher 客户端

```bash
git clone --depth 1 -b ng --recurse-submodules --shallow-submodules \
  https://github.com/minecraft-linux/mcpelauncher-manifest
cd mcpelauncher-manifest
git submodule update --init --force   # 注意：浅克隆后必须强制检出工作区
```

打补丁：

```bash
git apply /path/to/Minecraft-on-macOS/patches/0001-launcher-macos.patch
git -C game-window apply /path/to/.../0002-game-window-macos.patch
git -C libc-shim apply /path/to/.../0003-libc-shim-1.26.66.patch
cp cocoa-backend/window_cocoa.* cocoa-backend/window_manager_cocoa.* game-window/src/
```

配置（关键参数）：

```bash
cmake -B build -S . \
  -DBUILD_UI=OFF -DGAMEWINDOW_SYSTEM=COCOA \
  -DUSE_SDL3_AUDIO=OFF -DUSE_OWN_CURL=OFF \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCURL_LIBRARIES=<SDK>/usr/lib/libcurl.tbd \
  -DCURL_INCLUDE_DIR=<SDK>/usr/include
cmake --build build -j$(sysctl -n hw.ncpu)
```

## 2. ANGLE（可选，想用 Metal 后端才需要）

官方 `mvk-angle` 预编译是从 Edge 里拆出来的，**缺少 `EGL_ANGLE_platform_angle`
等扩展**，且 Metal 后端会崩。要自己编：

```bash
git clone --depth 1 -b angle-renderdragon \
  https://github.com/minecraft-linux/angle angle-src
```

### 2.1 GN 工具链（CIPD 不可达的绕法）

ANGLE 用 GN 构建，但 `gn` 二进制只通过 CIPD 分发（国内常不可达），Homebrew 也没有。
解决办法：**从源码编译 gn**。

```bash
git clone --depth 1 https://gn.googlesource.com/gn gn-src
# 浅克隆会让 gen.py 的 git describe 失败，需打补丁容错
CXX=clang++ CC=clang python3 build/gen.py   # 设置 CXX 可跳过 CIPD 工具链
ninja -C out                                # 产物 out/gn
```

### 2.2 依赖（DEPS）

`build/`、`buildtools/`、`third_party/*` 都是空的，正常由 `gclient sync` 填充。
`gclient` 依赖 CIPD 的 `vpython3`，不可用时按下面手工补：

| 缺失项 | 来源 |
|---|---|
| `build/` | `chromium.googlesource.com/chromium/src/build.git` @ DEPS 中 commit |
| `testing/` | `chromium/src/testing.git` |
| 各 `third_party/*` | 见 DEPS 条目，逐条 `git init + fetch --depth 1 <commit>` |
| `vulkan-deps/*` 子模块 | 见 `third_party/vulkan-deps/DEPS` |
| `build/config/gclient_args.gni` | **手工创建**（见下） |

`build/config/gclient_args.gni` 最小内容：

```gn
build_with_chromium = false
checkout_android = false
checkout_android_prebuilts = false
checkout_chromeos = false
checkout_nacl = false
generate_location_tags = false
checkout_angle_internal = false
checkout_angle_restricted_traces = false
```

还需要一个桩 `tools/clang/scripts/update.py`（只用于打印 clang 版本）：

```python
#!/usr/bin/env python3
import sys
if "--print-revision" in sys.argv: print("18.1.8")
sys.exit(0)
```

### 2.3 生成与编译

```bash
export PATH="$PWD/../gn-src/out:$PATH"
gn gen out/arm64 --args='target_cpu="arm64" is_debug=false \
  angle_enable_metal=true angle_enable_vulkan=false angle_enable_swiftshader=false \
  use_custom_libcxx=false use_custom_libcxx_for_host=false \
  clang_base_path="/usr" clang_use_chrome_plugins=false \
  treat_warnings_as_errors=false mac_deployment_target="12.0" mac_min_system_version="12.0"'
ninja -C out/arm64 libEGL libGLESv2
```

### 2.4 前置条件：Metal Toolchain

ANGLE 的 Metal 后端要预编译内置 shader，需要 Xcode 的 Metal Toolchain：

```bash
xcodebuild -downloadComponent MetalToolchain
```

## 3. 常见错误对照

| 现象 | 原因 | 解法 |
|---|---|---|
| `cannot locate symbol "glBindRenderbuffer"` | GLES 符号没接上 | 用 EGLUT/Cocoa 后端，别用 GLFW（macOS 上只有桌面 GL） |
| `EGLUT: failed to get an visual of id 0x0` | ANGLE 不提供 X11 visual | 换 Cocoa 后端 |
| `SIGSEGV in EGL_CreateWindowSurface` | 把 X11 Window 当指针传给 ANGLE | 必须传 `CAMetalLayer*` |
| `clock_gettime(CLOCK_MONOTONIC) failed` | bionic 与 Darwin 的 clock id 不同 | 不要盲目转发，保留 shim 的转换实现 |
| `-[CALayerArray frame]: unrecognized selector` | CAMetalLayer 被替换后释放 | 用 `retain` 持有 ObjC 对象 |
