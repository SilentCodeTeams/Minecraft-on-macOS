#!/bin/bash
# 把编译产物 + 游戏目录打成 .app
set -e
GAME_DIR="$1"
VERSION="${VERSION:-1.26.66}"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLIENT="${CLIENT:-$HOME/mcpelauncher-build/mcpelauncher-manifest/build/mcpelauncher-client/mcpelauncher-client}"
OUT="${OUT:-$PWD/Minecraft Bedrock $VERSION.app}"

[ -z "$GAME_DIR" ] && { echo "用法: build-app.sh <游戏目录>"; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT/Contents/"{MacOS,Frameworks,Resources}
cp "$CLIENT" "$OUT/Contents/MacOS/mcpelauncher-client"
ln -sfn "$(cd "$GAME_DIR" && pwd)" "$OUT/Contents/Resources/game"

PLIST="$OUT/Contents/Info.plist"
cat > "$PLIST" <<EOS
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Minecraft</string>
  <key>CFBundleDisplayName</key><string>Minecraft $VERSION</string>
  <key>CFBundleIdentifier</key><string>cn.silentstudio.minecraftbedrock</string>
  <key>CFBundleExecutable</key><string>MinecraftBedrock</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>NSHumanReadableCopyright</key><string>(C) SilnetStudio / SilentGameDev.</string>
</dict></plist>
EOS

cat > "$OUT/Contents/MacOS/MinecraftBedrock" <<'EOS'
#!/bin/bash
SELF="$(cd "$(dirname "$0")/../.." && pwd)"
export DYLD_LIBRARY_PATH="$SELF/Contents/Frameworks:/opt/homebrew/lib"
exec "$SELF/Contents/MacOS/mcpelauncher-client" -dg "$SELF/Contents/Resources/game" -fes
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
