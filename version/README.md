# version —— 版本清单与更新说明

每个版本一个文件夹，文件夹名就是版本号（与 app 的 `CFBundleShortVersionString` 一致）。

```
version/
  index.json                 # 总清单：latest + versions[]
  1.26.66/
    manifest.json            # 该版本的元数据（日期、频道、资源目录）
    changelog.md             # 该版本的更新内容
  1.21.72/ ...
```

## 约定
- `version/index.json` 的 `latest` 指向当前版本；`versions[].manifest` 指向各版本 manifest。
- app 读取 `version/index.json` → 按自己的版本号找到对应 `version/<版本号>/` → 读 `changelog.md`（更新内容）与 `manifest.json`。
- 新增版本：复制一个目录，改版本号、日期并更新 `index.json` 的 `latest`。
