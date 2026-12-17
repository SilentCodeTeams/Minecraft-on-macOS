#!/bin/bash
# 编译 mcpelauncher 客户端（自动检测平台: macOS / Linux）
set -e
case "$(uname -s)" in
  Linux) exec "$(cd "$(dirname "$0")" && pwd)/build-linux.sh" "$@" ;;
  Darwin) ;;
  *) echo "Unsupported platform: $(uname -s)" >&2; exit 1 ;;
esac
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${WORK:-$REPO_DIR/src}"

echo "== 1. 拉取源码 =="
mkdir -p "$WORK"; cd "$WORK"
if [ ! -d mcpelauncher-manifest ]; then
  git clone --depth 1 -b ng --recurse-submodules --shallow-submodules \
    https://github.com/minecraft-linux/mcpelauncher-manifest.git
fi
cd mcpelauncher-manifest
git submodule update --init --force    # 浅克隆后必须强制检出

echo "== 2. 打补丁 =="
git checkout -- . 2>/dev/null || true
git apply "$REPO_DIR/patches/0001-launcher-macos.patch"
git -C game-window apply "$REPO_DIR/patches/0002-game-window-macos.patch"
git -C libc-shim apply "$REPO_DIR/patches/0003-libc-shim-1.26.66.patch"
cp "$REPO_DIR"/cocoa-backend/window_cocoa.* "$REPO_DIR"/cocoa-backend/window_manager_cocoa.* game-window/src/

echo "== 3. 配置 =="
SDK=$(xcrun --show-sdk-path)
cmake -B build-cocoa -S . \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_UI=OFF \
  -DGAMEWINDOW_SYSTEM=COCOA \
  -DUSE_SDL3_AUDIO=OFF \
  -DUSE_OWN_CURL=OFF \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCURL_LIBRARIES="$SDK/usr/lib/libcurl.tbd" \
  -DCURL_INCLUDE_DIR="$SDK/usr/include"

echo "== 4. 编译 =="
cmake --build build-cocoa -j"$(sysctl -n hw.ncpu)"
echo "完成: $PWD/build-cocoa/mcpelauncher-client/mcpelauncher-client"
