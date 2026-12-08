#!/bin/bash
# 提示用户自备 APK（本仓库不分发游戏文件）
cat <<'EOS'
本仓库不包含、也不分发 Minecraft 游戏文件。

你需要自行准备官方 APK（建议版本 1.19.70 – 1.26.x），然后：

  unzip -q Minecraft.apk -d game-dir/ "lib/arm64-v8a/*" "assets/*"
  ./scripts/build-app.sh game-dir/

提取后目录结构应为：
  game-dir/lib/arm64-v8a/libminecraftpe.so
  game-dir/assets/...
EOS
