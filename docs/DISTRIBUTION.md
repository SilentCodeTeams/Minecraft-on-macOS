# 分发与版本结构

分发资源与版本清单一律在本仓库内，按版本号组织：

- `resource/<版本号>/` —— 分发资源（校验、说明等；DMG 走 Releases，不入 git）
- `version/<版本号>/` —— 该版本的 `manifest.json` + `changelog.md`（更新内容）
- `version/index.json` —— 全部受支持版本的清单，`latest` 为当前版本

## 更新查找流程

1. app 读 `version/index.json`（raw.githubusercontent.com，国内可走 gh-proxy）
2. 用自身版本号去 `version/<版本号>/manifest.json` 找到该版本
3. 读 `version/<版本号>/changelog.md` 显示更新内容
4. 新版本判断：`index.json.latest` 与当前版本比较

## 数据流约定

- manifest 里的 `resources` 指向 `resource/<版本号>/`
- `version/index.json` 的 `versions[]` 列出全部历史支持版本

## 版本索引 index/versions.yaml

- 应用「检查更新」只读 `index/versions.yaml`（全部版本），不再扫 `version/` 目录
- 字段：`latest`、`versions[] { version, release_date, channel, manifest, changelog, download, sha256 }`
- 隐私政策版本：`docs/privacy-version.json`（app 启动时比对，发现变更弹出 PKG 式同意窗口）
