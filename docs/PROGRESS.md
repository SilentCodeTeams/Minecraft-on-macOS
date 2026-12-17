# 当前进度（2026-12-08 20:20）

## 已完成
- Metal 后端稳定运行（无崩溃），渲染链路打通
- FBO 合成器：每帧取游戏 FBO 纹理画满窗口（1440x960，Retina 正确）
- 修复合成器黑屏闪烁（无纹理时沿用上一个有效纹理）
- 修复 GL 查询轮询死锁（glGetQueryObjectiv 可用性兜底）
- 信令 websocket：本机 ws→wss 代理转发认证头，真实服务返回 TurnAuth/Ping-Pong
- onResume 生命周期启用（上游被注释）
- AConfiguration 桩改为真实实现（原为返回垃圾的通用空桩）
- 输入路径验证可用（键盘/鼠标事件确实进到 WindowCallbacks）

## 当前阻塞（已定位）
- 游戏稳定停在“加载界面”背景，画面字节级不变
- 加载流程在 **资源加载阶段** 停住：
  - 资源打开次数停在 21000 次左右（多为 assets/resource_packs/*/__brarchive/...）
  - 累计读取停在 ~129 MB，之后不再增长
  - 引擎仍以 ~120fps 渲染同一帧，线程几乎全部空闲（cvwait）
- 所以不是渲染/网络/输入问题，是资源加载管线在某个点等待

## 关键数据
- 帧数持续增长（28440 帧/4 分钟），无崩溃
- 主线程会短暂等渲染线程的锁（每帧同步，正常）
- 未生成 options.txt、无世界存档 → 从未进入主菜单
- 1.21.72 与 1.26.66 表现一致；GL 与 Metal 后端表现一致

## 下一步候选
1. 定位最后打开的 brarchive 之后卡住的调用（AAsset_read 之后的解析/解码）
2. 检查 RenderDragon 纹理压缩格式支持（brarchive 解码路径）
3. 对比 1.21.72 资源集，确认是否某类资源（1.26 新 brarchive）导致卡死


---

# 2026-12-16 加载卡死 · 采样进展

## 新工具
- main.cpp 增加「全线程 PC 看门狗」：每 2s task_threads + thread_get_state 采样所有线程 PC/LR，linker::dladdr 解出模块+偏移（THPC: 行）
- 结论：主线程大部分时间在 __psynch_mutexwait（等 Rendering Pool(0) 的锁，短等 <15ms，属正常帧同步）
- Rendering Pool 仍在跑 GL_Clear（120fps 画面不变）
- 资源打开数停住：本次停在 #26000（上次 21000）→ **停点不固定**（standard_eyes / kai_hair 都出现过）
- 最后一次 JNI： #9234 OnRequestCompleted，之后无 JNI
- 无 >2s 的锁等待（死锁图未触发）→ 不是死锁，是加载逻辑在等一个永远不来的东西/在空转

## 符号化尝试
- libminecraftpe.so 无 .symtab（nm 只有 1 行；nm -D 仅 91k 导出符号）
- 0x11d34144 / 0x11d29520（主线程跑到时的 PC/LR）在导出表里无覆盖
- 映射是 Untagged 匿名映射（vmmap 无路径），atos 不可用

## 下一步
- 找社区 1.26.66 符号表（或 lldb attach 看真实调用栈）
- or 在关键 shim（mutex 等待 >50ms 时打印 owner PC）定位等待链
- or 检查 FakeLooper pollAll 空转是否造成饥饿


## 采样补充（sample 调用图）

主线程 341 样本分两块：
- 136 → 124 在 shim::pthread_mutex_lock 等 Rendering Pool(0) 的锁（帧同步，短等）
- 86 → 67 → 64 在 **cthread_yield → swtch_pri**（主动让出 CPU 的**自旋等待**）

→ 主线程是在一个「spin wait 等某条件」的循环里 —— 不是死锁，等的东西没来。
相关调用链（未符号化）：
0x12272cca0 → 0x122ce3f9c → 0x12412fbdc → 0x1241311a0 → 0x1241381bc → 0x125c45790 → 0x12510ea78 → 0x125059ea8 → 0x123dd6e88 → 0x12437dd80 → 0x123dd0290 → cthread_yield


## 自旋链符号化（最近导出符号）

- 0x7b6ebdc → V8 compiler MemoryOptimizer 附近
- 0x7815e88 → v8::internal::Runtime_HasFastProperties 附近
- 0x780f290 → v8::internal::Runtime_SetAllocationTimeout 附近
- 其余在 V8 / 游戏大量无名区间（仅导出表，无内部符号）

→ 主线程的 cthread_yield 自旋发生在 **V8（Gameface JS 引擎）相关代码**里；
  一批未命名 worker 线程（6707089..6707103 等 ~15 个）全在 shim::pthread_cond_wait —— **空闲**
  若主线程在等某个 V8 编译/任务 job，这些 worker 没有活干 → 任务没被排上或等的东西不是任务。

Gameface Layout 线程 278/341 在 cvwait（空闲）。


## Round3

- 重启后 t+2s/7s/17s/32s 截图 sha 全部相同 → 画面从很早就**全黑**（此前叙述的“加载背景”其实是黑屏）
- fbo-content-probe 从第一帧 sum=0；composed quad 的 tex 自早期起恒为 68（fallback lastGoodTex）
- 资产文件总数 13137，asset open 累计 #26000（多次重复打开）；persona/__brarchive/pieces 共 64 个文件，停点总在 persona pieces 附近
- 主线程最外层帧 0x12272cca0 / 0x122ce3f9c 用校准 base 后落在导出符号的 gap 里（无法命名）


## Round4: FakeLooper review 实测结论

- addFd 只有 2 次: fd=7 ident=0 events=1 cb≠0; fd=9 ident=1 events=1 cb=0 —— events 都是 INPUT(1)=POLLIN，常量错位不影响
- 游戏每次 pollOnce 传 timeout=0（自己轮询），不改 timeout 语义
- LOOPERDBG pollhit 全程仅 3 次（fd9×2, fd7×1），停住后再无事件 → 等待的「完成消息」没被 post
- 另：kMaxFbo 256→65536 扩展后 lookup 命中(69)，但纹理内容仍为黑（probe sum=0）→ 说明游戏画的 FBO 本身是黑的，不是查找失败
- fbo-scan 扩到 1200 在 frame 6000/12000（跑到 40s 未到 6000 帧，未执行）


## Round5

- 检查 GL sync/fence：SYNCDBG 0 次（没有 glClientWaitSync），swappy 只被 hook 没被用
- 9 个 Missing native symbol 在启动时出现（nativeInitializeXboxLive / nativeinitializeLibHttpClient / WebView_urlOperationSucceeded / PlayIntegrity etc）
- hbui 资源: assets/assets/gui/dist/hbui/index-*.js (2.4MB) + gameplay bundles
  → 加载界面很可能是 hbui 的 React app（有 loadingTaskState/loadingProgressPercent/loadingMessage 等）
  → 推测：UI 在轮询一个 native loading task 状态，任务完不成 → 永远 loading
- 下一步：找 loadingTaskState 的来源（hbui native binding / 哪个 native task），看它卡在哪


## Round6: Game version 0.0.0.0 → AndroidManifest.xml 缺失（重要）

- 日志: "Game version: 0.0.0.0" → MinecraftVersion::init 只在 game/AndroidManifest.xml 存在时调用
- game 目录里没有 AndroidManifest.xml → 所有 isAtLeast 补丁跳过
- 从 APK 解出 AndroidManifest.xml 放到 game 目录后: **Game version: 1.26.66.1** ✔
- 立刻触发 1.26.10+ 分支: 需要 Frameworks/mvk-angle/libEGL.dylib + MoltenVK_icd.json
  → 没有 → 日志: "Failed to find ... Expect seeing a black screen, you have been warned"
- 现有 ANGLE 构建（out/arm64）是 angle_enable_vulkan=false（Metal only）
- 开始编 ANGLE Vulkan 版:
  - gn gen out/arm64-vulkan (angle_enable_vulkan=true)
  - 补了 third_party/vulkan-deps submodules (vulkan-headers/loader/tools) + vulkan_memory_allocator@56300b29
  - gn gen OK (636 targets), ninja libEGL libGLESv2 在跑 (~753 目标)


## Round7 大突破：Vulkan ANGLE -> 游戏能进主菜单

1. **AndroidManifest 缺失**（上轮）：已从 APK 解出 AndroidManifest.xml 放到 game 目录。Game version 1.26.66.1
2. **1.26.10+ 需要 ANGLE Vulkan (mvk-angle)**
   - 编了 out/arm64-vulkan（angle_enable_vulkan=true；新增 vulkan-deps submodules + vulkan_memory_allocator）
   - 部署 Frameworks/mvk-angle/{libEGL,libGLESv2,MoltenVK_icd.json,libMoltenVK.dylib}
   - 同时把 Frameworks/libEGL.dylib,libGLESv2.dylib 替换成 vulkan build（旧 metal 备份 angle-metal-backup/）
   - 启动脚本 MCPE_EGL_BACKEND=vulkan；initEgl 加 "vulkan" pref 分支（单后端强制 platform display）
   - 结果 renderer = "ANGLE (Apple, Vulkan 1.1.334 (Apple M4 Max), MoltenVK-0.2.2209)"
3. **UV 翻转**：Vulkan FBO 纹理 Y 方向与 GL/Metal 相反 → usedBackend 保留 "vulkan"，合成器用 vertsVK (v 不翻) → 画面方向正确
4. **鼠标按钮编号**：Cocoa buttonNumber 0 基 → Android 按钮号 左=1 右=2 中=3（对齐 SDL3）→ 点击生效
5. **鼠标坐标缩放**：localPoint 返回 point → 乘 backingScaleFactor 得到游戏用的像素坐标 → 点击位置正确
6. **语言**：AConfiguration getLanguage/getCountry 改为系统 CFLocaleCopyPreferredLanguages（zh / CN）。CFGDBG 显示游戏启动时确实调用（一次）。但 UI 仍英文。
   - 用户手动在游戏里切换中文成功（界面变中文）
   - 但重启又变回英文 → 无任何文件被写（mtime 未变）→ 设置不持久
   - 猜测：Android per-app locale 或设置保存 API 未实现
7. **存储警告**：PLAY 页 "Local storage is full" / "You are playing on an external storage"
   - CREATE NEW WORLD 的 CREATE 按钮灰掉 → 建不了世界！
   - getUsableSpace / calculateAvailableDiskFreeSpace / getAllocatableBytes 被调 → 返回 1TB
   - supportsSizeQuery → true
   - statvfs shim 没被调用（加了 STATVFSDBG 没出现）
   - 文案 key: hbui.Storage.StorageBanner.localStorageFull；JS 从 core.device.storage bridge 拿 isStorageFull/storageUsed/storageSize/supportsSizeQuery
   - core.locale bridge 也有 locale
8. **Mojang 开屏**：启动前几帧是红色比例失调的条纹（MOJANG logo 失真）→ 尚未修
9. 调试日志目前很多：CFGDBG/STORDBG/INPUTDBG/THPC/...


## Round8: 进入世界成功！

- 实验：supportsSizeQuery -> false（main_activity.cpp）→ 存储满横幅绕过；创建世界成功
- 世界目录: games/com.mojang/minecraftWorlds/GzCom44q-rQ=/ （level.dat, db, levelname.txt...）
- 加载进度走完后进入游戏: 森林、血量/饥饿条、快捷栏、新手引导 "Look around - Use your mouse to turn"
- 🎉 游戏可以玩了
- 遗留:
  1. 左下角露出一大块 UI texture atlas（vanilla ui.brarchive 整张贴图）→ 视觉 bug
  2. 语言设置不持久（重启回英文）
  3. Mojang 开屏红字失真
  4. 存储 full 的正确修法（现在是 supportsSizeQuery=false 绕过）
  5. onboarding 状态不持久（重启又出现 Welcome/Get started）
- 用户把窗口改大到 1728x995（截图1666x960）


## Round8-9: 鼠标转视角成功 + 语言持久化 + 世界重进

- mouse look 修复: cursorDisabled 时 NSView mouseMoved 用 NSEvent deltaX/deltaY * backingScaleFactor → handleMouseMove(...,true) → WindowCallbacks::onMouseRelativePosition
  → 用户确认：鼠标转视角映射成功
- 语言/配置持久化：世界创建并玩过后，再重启→中文界面 + 存档（世界 1）都在 (onboarding 也不再出现)
- supportsSizeQuery=false 后：local storage full 横幅消失；只剩「外部存储器」提示
- 世界缩略图洋红 (missing texture) — 说明 world thumbnail 截图失败
- **左下角整张 item/UI atlas** 仍在（in-game HUD，native Ore UI）; 尺寸随窗口大小/全屏变化（窗口小→atlas 更大；全屏→回左下角等比）；不在 hbui JS 里
- 性能: 加载期间 CPU 582~670%, RSS ~1.7GB, 重进世界花了 ~1min+
- 需要留意：我们大量调试打印/探针 (fbo-content-probe 每60帧 glReadPixels, THPC 每2s) 也费时


## Round10: 游戏内 Microsoft 登录（mcpelauncher-webview）

- 现状: build XAL_WEBVIEW_USE_QT=ON → XalWebViewQt::show 找 PATH 里 mcpelauncher-webview → 找不到 → "mcpelauncher-webview not found"
- 写了 macOS 原生版: tools/mcpelauncher-webview.m (WKWebView 窗口)
  - usage: mcpelauncher-webview <starturl> <endurlprefix>
  - 导航到 endurlprefix 开头的 URL → print(stdout) → exit 0
  - 关闭窗口 → exit 3
  - 编译: xcrun clang -fobjc-arc -framework Cocoa -framework WebKit -O2 -o App/Contents/MacOS/mcpelauncher-webview
  - 启动脚本加: export PATH="$SELF/Contents/MacOS:$PATH" (findInPath 走 PATH)
- 实测: 点登录 → helper 被 fork: URL = sisu.xboxlive.com/.../splash.html?msa=https://login.live.com/oauth20_authorize.srf...
  endurlprefix = ms-xal-0000000048183522://auth
  → WKWebView 窗口标题「Minecraft — Microsoft 登录」显示 Minecraft logo + 请登录你的帐户 + 登录按钮 ✓
- 下一步: 用户用真实 MS 账号完成登录 → 回调 URL → 游戏登录正版


## Round11: 游戏内 Microsoft 登录成功 ✓

- helper 加导航日志 /tmp/mc_webview.log + 前缀匹配改大小写不敏感
- 登录流程日志: splash → login.live.com/oauth20_authorize.srf → account.live.com/App/Confirm → ... → 
  **nav: ms-xal-0000000048183522://auth/?code=...** → delegate 捕获 → stdout → exit 0
- 接着游戏会起新的 webview (index.html) 做 XBL token 交换 → 成功
- 主菜单显示玩家代号 UneasyShoe13675（之前是「努尔」）; 成就/头像/在线 presence 接口 200
- 用户确认是自己的账号，正常
- 需要 npm: 登录后 settings 都还在（语言中文）


## Round12: Backspace 删除文字修好

- 现象: 文本框里按退格没反应
- 原因: 上游 GLFW 的 key callback 在 PRESS/REPEAT 时把 BACKSPACE→onKeyboardText("\x08")、DELETE→"\x7f"、ENTER→"\n"；
  我们的 Cocoa handleKeyboard 缺了这段 → TextInputHandler::onTextInput 的 \x08 退格分支永远走不到
  (另: NSTextInputClient 的 doCommandBySelector 是空实现)
- 修复: handleKeyboard 里 isDown 时加 三 个 onKeyboardText 调用 (与上游一致)
- 验证: 「添加新服务器」→ 服务器地址 输入 mc.silentstudio.cn ✓、端口 19132 用退格删空 ✓
- 同时: 重启后主菜单显示「正在用 Microsoft 账号登录……」→ 登录态持久 (token 缓存)


## Round13: atlas 假设测试

- 设「轻触→摇杆可见性」= 始终隐藏 → 进世界 atlas 仍在 → 不是摇杆
- 尝试 视频设置 → 隐藏 HUD 定位 → 未完成（点错进 社交面板）
- 社交面板显示: UneasyShoe18675(你) 在生存模式下游玩, 好友 assistant2016 离线
- atlas: 地形 atlas 整张, 约 1024 drawable px, 左下角
- 下一步: 对比进世界后 GL 调用/UI 层; 或者做 UI 二分


## Round14: atlas 追踪继续

- 加了 skip 试验（/tmp/mc_skip_tex + SKIPDBG 日志）: updSkipTex 能读到文件（skip tex changed 日志），但没出现 "skipped draw"
  → 设的候选（9、117 等）在设置后没有再被画过（可能只画一次）
- GTDBG 组合（本轮）: glyph 1036, prog116 6 张 1024 贴图 117/166/313/301/309/308, 1133, 1210 3456x1920, 44 1442x966
- 试过 17 个 skip 候选都不影响 atlas（那轮还没 SKIPDBG 日志）
- 尝试从设置→视频找「隐藏 HUD」: 滚侧栏成功看到「视频」, 点它又跳回暂停菜单（导航玄学）
- Minecraft Wiki《世界加载屏幕》没写 Bedrock 进度条阶段; 从日志看 1/3 阶段在读 structure nbt (世界生成)


## Round15: 纹理数组排除 + 皮肤文件选择器正常

- 加了 glTexImage3D / glTexStorage2D/3D 的 trace 钩子 + 任意 texture target 的 bind 跟踪
  → texImage3D/texStorage3D 计数 = 0 → Bedrock 不用 GL 纹理数组 → 排除
- 更衣室→选择新皮肤：按钮一开始灰色（数据加载中），加载完变绿
  → 点了弹出 macOS 系统 NSOpenPanel 窗口「Select image」(904x448)，能看到 Desktop 的 png 文件
  → 文件选择器（FILEPICKER_USE_COCOA）正常 → 「选择皮肤灰」只是加载中的临时态，不是磁盘权限问题


## Round16: DUMPDBG 全量 dump + skip 循环无效发现

- 用户更正: atlas 的 hover 是透传的（不挡交互）→ 否决「交互层挡住」的假设; 并说「贴图出现前会卡一下」
- 全量 draw dump (300 条): 113 combo, 所有候选 w=0 h=0（尺寸未记录, 之前 512 门槛全滤掉了）
- 用 120 个 dump 候选做 skip 循环 — 但之后查 log: **"SKIPDBG: skipped draw" 计数 = 0**!
  → skip 值只在循环末尾变过 2 次 (749→927→932)：说明 updSkipTex 的 256-call 计数器几乎不涨
  → 世界里的 draw 很少走 traceDrawElements/traceDrawArrays → 可能走的是别的 draw 变体 (BaseVertex/Instanced)
- 试过把 轻触→控制模式 改成「摇杆并瞄准十字线」→ atlas 仍在 → control-mode 无关
- 副作用: 滚动时 难度 被误点成 简单 (原普通)、控制模式被改了 — 未改回


## Round17: 重大发现 — 合成源切到 fbo 67 (1024x512) / fbo 65 (1440x960)

- 加 time-based updSkipTex (0.25s) + draw 变体 hooks; 世界 dump 全是 drawArrays, count 几千 (地形)
- 仍无 skipped draw (104 个候选 loop 过后) → 跳过尝试没帮上
- **日志发现 #4800 起 composed quad 的源从 fbo=65 tex=43 (1440x960) 变成 fbo=67 tex=73/78 (1024x512)**
  - 1024x512 = 正好 atlas 尺寸; 切换时刻 ≈ atlas 出现时刻 (伴随 ddui/styling.brarchive, texImage2D 709...)
  - glGetTexLevelParameteriv: tex73 height=512 (width 1024) ✓
  - fbo-content-probe fbo=67 sum=0 (中心像素0) — 说明 probe 不可靠/内容怪
- **覆盖开关 /tmp/mc_use_fbo: 写 65 → 合成从 fbo65 采样：atlas 消失！同位置变成黑色方块 (0..1020, 500..1000)**
  - 内容是新帧（提示文字在变）→ fbo65 是同时在渲染的另一份画面
  - 即：fbo65=屏幕(该区黑), fbo67=屏幕(该区 atlas)
  - 说明「atlas 的绘制也许是在 1024x512 的那份渲染里特有的」
- 撤掉 override 恢复原样


## Round18: 自动 dump 首次 1024x512 帧 + fbo 纹理 dump

- 修了 skip 的 bug：traceDrawElements 的 dump 在 skip 之前（导致看不到），且 skip 无日志 → 挪前并加 SKIPDBG (DE) 日志
  → 确认 skip 是真的有效的（对 fbo1230 的 79 个候选 tex 逐个 skip，SKIPDBG 到 20 上限，edge 5724 无变化 → 79 个都不是 atlas）
- 从 #4800 开始的后半段 render: 先画 fbo0 世界 (tex3 地形 drawElements count 千) + fbo1201 的 222 个 quad (prog108 count6, 1024x512)
  - 世界内 dump 发现: 游戏自己会用 tex72 (1024x512 层) 画进 fbo0 (prog262 count36) → 这一层是合法中间层
  - 没有 glBlitFramebuffer/glBlitNamedFramebuffer/glCopyImageSubData/glCopyTexSubImage2D 调用
- 在第一次 1024x512 viewport 出现时自动 dump (/tmp/mc_dumpframe) → 第一帧 fbo1201 有 222 个 dA (prog108)
- 新增 /tmp/mc_dumptex：glReadPixels 整个 fbo1201 → /tmp/fbo_dump.raw + txt → PNG 转出
  - 加载阶段 dump: 83% 黑 + 底部一条 (过渡帧?)
  - 世界内 dump: 3252 色, 边缘密度图里上下有画面/中间黑... 没看出 atlas 的矩形（可疑, 待再确认）
- 用户观察: 进度可能 1/3 或 60-70% 时出现 atlas（时机不固定）, 60-70 卡住→不走进度条直接进游戏


## Round19: scissor/vp 标注 + TexSubImage2D 排除

- dump 加 sc=%d,%d,%d,%d vp=%d,%d,%d,%d，窗口 300→3000；11 个 DUMPDBG 站点改好
- fbo67 的 2190 条 draw 的 sc/vp 都是整屏 1024x512 → 无可用的局部裁剪线索
- 3000 条窗口 (~10 帧)：5 种组合，全是 dA（prog108 fbo67 2190；fbo0 484 等）
- glTexSubImage2D hook：153 次，全是 tex1036/941 字形小块；无 1024x512 大块上传 → 排除
- web 搜索无果（无类似已知 issue）
- 用户观察：出现时机在 1/3 或 60-70% 不固定；60-70% 卡住后进度条未走完直接进游戏

## Round19: 1.26.71 攻关（2026-12-17）

1. **FMOD getVersion**：1.26.71 的 libminecraftpe 需要 `FMOD::System::getVersion(unsigned int*, unsigned int*)`；宿主 `libfmod.dylib` 没有 → launcher 对 `1.26.71*` 加 `-df`（用游戏自带 libfmod.so）
2. **新增符号**：`AAsset_openFileDescriptor64`（fake_assetmanager，写 mkstemp fd）、`__pread64_chk`（libc-shim）
3. **getauxval**：之前永远 return 0 → 实现 AT_PAGESZ→getpagesize()、AT_RANDOM、AT_CLKTCK、AT_PLATFORM
4. **environ**：`{"environ", environ}` 应为 `&environ` → 修掉 libMallocRedirect constructor 的 SIGSEGV（lldb: fault addr 0x752f3d4854415043 = ASCII "CPATH=/u"）
5. **堆错配**：libMallocRedirect.so (mimalloc) 与 libc++_shared 的 system malloc 相撞 → `pointer being freed was not allocated`。把 libMallocRedirect 的导出符号改名（malloc→mallod 等）+ libc-shim alias → 统一 system malloc
6. **MAP_FIXED**：to_host_mmap_flags 把 MAP_FIXED 误写成 macOS 的 MAP_FILE（=0）→ 固定地址 mmap 失效 → __bzero 写 80MB PROT_NONE 区 → SIGBUS。改回 `ret |= MAP_FIXED`

→ 1.26.71 进主菜单（73 FPS）✅

## Round20: 典型版本扫（bbk.endyun.ltd / OneDrive）+ 测试版

来源：bbk.endyun.ltd（MC版本库）→ api.mcarc.top/search_version / get_version → /api/get_link → openlist.endyun.ltd/d/... (OneDrive 直链)

典型正式版：1.19.83 / 1.20.81 / 1.21.132 / 26.0 / 26.40 / 26.70 全过；测试版：26.70.26 / 1.21.130.28 全过。

 새로 修的：
- `-df` 无条件（所有版本都用游戏自带 libfmod.so）→ 1.19.83 的 `FMOD::System::getCPUUsage` 缺失
- cocoa_proc_addr：EXT 别名要在 dlsym 之前 + dladdr 验真（macOS `dlsym(handle)` 找不到时会全局 flat lookup → Apple libGL.dylib 的 glQueryCounter）→ 1.20.81；也在 libEGL syms 加了 glQueryCounter→EXT wrapper
- `g_mceSharedNotice` 加 copy（无 ARC → autoreleased NSString 存 static 后 dangling → NSAlert setInformativeText 偶发 SIGSEGV）→ 1.21.132、26.0
- mcport stage_prepare 自动给 libMallocRedirect 打符号改名补丁（malloc→mallod 等；之前 1.26.71 手动）→ 26.70
- short_version：4 段 beta 不再截断（1.26.70.26 不再和 1.26.70 撞目录）
