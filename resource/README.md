# resource —— 分发资源

本目录存放分发资源，按版本号分目录：

```
resource/
  1.26.66/    # 1.26.66 的分发资源
  1.21.72/    # 1.21.72 的分发资源
```

## 说明
- DMG 文件超过 GitHub 单文件 100 MB 的硬限制，不能提交进 git；
  DMG 走 GitHub Releases 资产，本目录放该版本的 `SHA256SUMS`、下载说明等小文件。
- 图片 / 图标（体积小的）可以直接放本目录。
- 下载索引在 [`../version/index.json`](../version/index.json)。
