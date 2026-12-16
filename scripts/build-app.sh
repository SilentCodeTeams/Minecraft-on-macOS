#!/bin/bash
# 把编译产物 + 游戏目录打成 .app
set -e
GAME_DIR="$1"
VERSION="${VERSION:-1.26.66}"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLIENT="${CLIENT:-$REPO_DIR/src/mcpelauncher-manifest/build-cocoa/mcpelauncher-client/mcpelauncher-client}"
OUT="${OUT:-$REPO_DIR/dist/Minecraft Bedrock $VERSION.app}"

[ -z "$GAME_DIR" ] && { echo "用法: build-app.sh <游戏目录>"; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT/Contents/"{MacOS,Frameworks,Resources}
cp "$CLIENT" "$OUT/Contents/MacOS/mcpelauncher-client"
ln -sfn "$(cd "$GAME_DIR" && pwd)" "$OUT/Contents/Resources/game"
cp "$REPO_DIR/assets/AppIcon.icns" "$OUT/Contents/Resources/AppIcon.icns"

PLIST="$OUT/Contents/Info.plist"
cat > "$PLIST" <<EOS
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Minecraft</string>
  <key>CFBundleDisplayName</key><string>Minecraft $VERSION</string>
  <key>CFBundleIdentifier</key><string>cn.silentstudio.minecraftbedrock.mac.$VERSION</string>
  <key>CFBundleExecutable</key><string>MinecraftBedrock</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>NSHumanReadableCopyright</key><string>(C) SilentStudio / SilentGameDev.</string>
</dict></plist>
EOS

cat > "$OUT/Contents/MacOS/MinecraftBedrock" <<'EOS'
#!/bin/bash
SELF="$(cd "$(dirname "$0")/../.." && pwd)"
export DYLD_LIBRARY_PATH="$SELF/Contents/Frameworks:/opt/homebrew/lib"
GAME="$SELF/Contents/Resources/game"
BIN="$SELF/Contents/MacOS/mcpelauncher-client"
CFG="$HOME/Library/Application Support/MinecraftonmacOS/render-backend.txt"

# 上次渲染成功的后端优先；若启动即失败，自动换另一个后端重试
PREF=""
[ -f "$CFG" ] && PREF="$(cat "$CFG" 2>/dev/null)"
ORDER=()
[ -n "$PREF" ] && ORDER+=("$PREF")
for BE in metal egl; do
  [ "$BE" = "$PREF" ] || ORDER+=("$BE")
done

for BE in "${ORDER[@]}"; do
  echo "[launcher] trying backend: $BE"
  MCPE_EGL_BACKEND="$BE" "$BIN" -dg "$GAME" -fes
  code=$?
  # 该后端写出了成功标记 → 说明是用户正常关窗
  if [ -f "$CFG" ] && [ "$(cat "$CFG" 2>/dev/null)" = "$BE" ]; then
    exit 0
  fi
  echo "[launcher] backend $BE failed (exit $code), trying next"
done
exit 1
EOS
chmod +x "$OUT/Contents/MacOS/MinecraftBedrock"

# ANGLE 库（若存在）
for L in libEGL libGLESv2 libMoltenVK; do
  for P in "$REPO_DIR/angle/$L.dylib" "/opt/homebrew/lib/$L.dylib"; do
    [ -f "$P" ] && cp "$P" "$OUT/Contents/Frameworks/" && break
  done
done

# 修依赖路径，保证从任意目录双击都能跑
BIN="$OUT/Contents/MacOS/mcpelauncher-client"
install_name_tool -change "./libEGL.dylib" "@executable_path/../Frameworks/libEGL.dylib" "$BIN" 2>/dev/null || true
install_name_tool -add_rpath "@executable_path/../Frameworks" "$BIN" 2>/dev/null || true
for LIB in "$OUT"/Contents/Frameworks/*.dylib; do
  [ -f "$LIB" ] || continue
  install_name_tool -id "@rpath/$(basename "$LIB")" "$LIB" 2>/dev/null || true
  codesign --force --sign - "$LIB" 2>/dev/null || true
done
codesign --force --sign - "$BIN" 2>/dev/null || true

echo "完成: $OUT"
