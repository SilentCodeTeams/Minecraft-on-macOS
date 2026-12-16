# WORKSPACE

仓库根 = 工作区根。所有大文件在 gitignore 里，不进 git。

| 路径 | 内容 |
|---|---|
| `apks/` | 原版 APK（1.26.66.1、1.21.72.01），不进 git |
| `versions/<ver>/game/` | 解包后的游戏资源（AndroidManifest/assets/lib） |
| `src/mcpelauncher-manifest/` | mcpelauncher 源码工作树（已打我们补丁，含 build-cocoa） |
| `src/angle-src` `gn-src` `depot_tools` `toolchain` `metal-bin` | ANGLE Vulkan 构建工具链 |
| `dist/` | 打包出来的 app（当前：Minecraft Bedrock 1.26.66.app） |
| `dist/legacy-dist/` | 早期打包遗留（bin/lib/run.sh） |
| `docs/` `scripts/` `patches/` `cocoa-backend/` `tools/` | 仓库原有文档/脚本/补丁 |

## 一键构建（mcport）

```bash
./mcport                       # 自动：检测 → 找 APK → unpack → prepare → build → package → verify
./mcport --apk apks/minecraft-1.26.66.1.apk
./mcport --dry-run             # 只打印将要做的事
./mcport --force               # 忽略已解包/已编译缓存，强制重来
./mcport --check               # 只做系统/环境检查
```

## 常用命令

```bash
# 重新编译 client（已 configure 过）
cmake --build src/mcpelauncher-manifest/build-cocoa -j14
# 或从零：scripts/build-client.sh
# 组装 .app
scripts/build-app.sh versions/1.26.66/game
```

> 迁移记录：原 `MC-Cilent/` 的 apks / game-* / app / angle 工具链已并到这里；
> `~/mcpelauncher-build/mcpelauncher-manifest` → `src/mcpelauncher-manifest`（CMake 已重新 configure）。
