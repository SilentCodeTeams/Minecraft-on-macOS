#!/bin/bash
# 把 .app 打成 DMG
set -e
APP="$1"
[ -z "$APP" ] && { echo "用法: make-dmg.sh <xxx.app>"; exit 1; }
NAME="$(basename "$APP" .app)"
OUT="${OUT:-$PWD/$NAME.dmg}"

STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "$NAME" -srcfolder "$STAGE" -ov -format UDZO "$OUT"
rm -rf "$STAGE"
echo "完成: $OUT"
