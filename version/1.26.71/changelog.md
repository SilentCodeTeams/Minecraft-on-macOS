# Minecraft on macOS 1.26.71

发布于 2026-12-17

## 新增
- 支持 Minecraft Bedrock 1.26.71（Android ARM64）
- 修复 libc-shim 的 mmap flag 翻译：MAP_FIXED 之前被误写成 macOS 的 MAP_FILE（=0）→ 固定地址映射失效 → __bzero 写 PROT_NONE → SIGBUS
- 处理 1.26.71 的 libMallocRedirect.so（mimalloc）与 libc++_shared 的 system malloc 堆错配：停用 libMallocRedirect 的导出符号 -> 全系统 malloc
- libc-shim: AAsset_openFileDescriptor64、__pread64_chk、getauxval 真实现、environ 符号修正
- 1.26.71 起 launcher 使用 -df（宿主 libfmod 缺 FMOD::System::getVersion → 用游戏自带的 libfmod.so）

## 下载与校验
- 分发资源：resource/1.26.71/
- 版本清单：index/versions.yaml

## 更新日志 26-12-17.1248
- 修复新版本联机问题
