# mcport 的设计小心思

> 说明：这些不是「功能清单」，而是我们在打磨自动构建时的取舍与哲学。

## 1. 编译即打包 — 没有「只编译不打包」这种中间态

用户看到的是「[3/5] 编译」，但流水线从拆完 APK 就在为最终产物服务：

- 编译出来的 `mcpelauncher-client` 直接就位，紧接着指到 app bundle 的路径；
- 4/5 打包（Info.plist / Frameworks / Resources / 签名）；
- 5/5 验证（文件齐全 / codesign / @executable_path 链接）；
- 最后是**冒烟测试** —— 默认就会跑（`--no-smoke` 才跳过）。

也就是：**不存在「先给你一堆半成品，过几天再说」**——每次 `./mcport` 是一次完整的、可验证的交付。

## 2. 兼容性检查 → 直接冒烟 → 不合格就删掉

`[兼容检查]`：`nm -D -u libminecraftpe.so` 的未定义符号，减掉
（游戏其它 .so + mcpelauncher-mac-bin 库 + client 二进制 + libc-shim 提供的名字）→
跟**同系列**（major.minor 相同）的上一版比，**新增未满足符号** → 直接 die，**拒绝打包**。

然后 `[冒烟测试]`：真的把刚打好的 app 拉起来跑 12 秒：

- 12 秒没崩 → `[ok] 运行 12 秒没崩（窗口应已出现）`
- 崩了 → 自动读 `/tmp/mc_app.log` 分层归因：
  1. 信号（SIGSEGV / SIGABRT / …）
  2. `notifylldb <path> <base>` 基址表，把 backtrace 每帧地址映射回「模块+偏移」→ 调用链
  3. 关键字：`cannot locate symbol` → 缺 shim；`POINTER_BEING_FREED_WAS_NOT_ALLOCATED` → 堆错配
  4. 给出结论 → **删除 dist 里的 app** → `die`（exit 1）：「冒烟测试未通过 → 已删除 dist 里的 app（拒绝产出）」

**不合格的东西不留在 dist 里**——不给你一个「看着像是打好了、其实是废物」的 app。

## 3. 这一切都是纯 bash + 系统工具

`nm` / `awk` / `sort` / `comm` / `grep` / `sed` 做集合与归因，不依赖 python3。
（曾用 python3 内联，后来全部改成 bash；包括 bash 3.2 + `set -u` 下空数组的坑也踩过。）

## 4. 防 iCloud 删不干净

`_mcport_rmrf`：`rm -rf` 失败就 chmod 再删 → 再不行 rename 后再删；
删不干净直接 die（不然会 `cp` 到残留目录里，出现 `game/game` 嵌套 → 缺 libminecraftpe.so）。
