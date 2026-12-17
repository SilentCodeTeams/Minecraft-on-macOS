#!/bin/bash
# Linux (aarch64) 构建脚本 — 对应 build-client.sh 的 macOS 流程
set -e
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${WORK:-$REPO_DIR/src}"
MANIFEST="$WORK/mcpelauncher-manifest"
BUILD="$MANIFEST/build-linux-clang"

if [ "$(uname -s)" != "Linux" ]; then
  echo "build-linux.sh 只在 Linux 上运行 (当前: $(uname -s))" >&2; exit 1
fi

echo "== 1. 源码 =="
if [ ! -d "$MANIFEST" ]; then
  echo "找不到 $MANIFEST — 先准备好源码树" >&2; exit 1
fi

echo "== 2. 依赖检查 =="
for c in cmake ninja clang clang++ pkg-config gcc; do
  command -v $c >/dev/null || { echo "缺少: $c"; exit 1; }
done
pkg-config --exists gtk+-3.0 || { echo "缺少 libgtk-3-dev"; exit 1; }
pkg-config --exists webkit2gtk-4.1 || { echo "缺少 libwebkit2gtk-4.1-dev"; exit 1; }
pkg-config --exists ayatana-appindicator3-0.1 || { echo "缺少 libayatana-appindicator3-dev"; exit 1; }

echo "== 3. 配置 (GAMEWINDOW_SYSTEM=EGLUT, clang) =="
cmake -S "$MANIFEST" -B "$BUILD" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_UI=OFF -DBUILD_WEBVIEW=OFF \
  -DGAMEWINDOW_SYSTEM=EGLUT \
  -DUSE_OWN_CURL=OFF \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
  ${NLOHMANN_JSON_SRC:+-DFETCHCONTENT_SOURCE_DIR_NLOHMANN_JSON_EXT="$NLOHMANN_JSON_SRC"}

echo "== 4. 编译 =="
cmake --build "$BUILD" -j"$(nproc)" --target mcpelauncher-client

echo "== 5. mcpelauncher-webview (GTK3 + WebKit2GTK) =="
WEBVIEW_SRC="$MANIFEST/mcpelauncher-webview/mcpelauncher-webview-linux.c"
if [ -f "$WEBVIEW_SRC" ]; then
  gcc -O2 "$WEBVIEW_SRC" -o "$BUILD/mcpelauncher-client/mcpelauncher-webview" \
    $(pkg-config --cflags --libs gtk+-3.0 webkit2gtk-4.1)
fi

echo "完成: $BUILD/mcpelauncher-client/mcpelauncher-client"
