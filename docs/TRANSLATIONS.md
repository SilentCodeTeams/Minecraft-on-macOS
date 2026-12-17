# 翻译 / Translations

壳（启动器界面）的界面语言，**中英优先**：简体中文、繁體中文、English 由官方维护。
其余语言欢迎社区贡献；通过 PR 提交即可。

## 在哪改

界面字符串都在 `cocoa-backend/window_cocoa.mm` 的 `kMceLangStr` 表里，格式：

```c
{ "zh-Hans", "key", "文本" },
{ "en",     "key", "text" },
```

## 怎么贡献一种语言

1. 在 `kMceLangStr` 里找 `"en"` 的行（这是基准）。
2. 复制一份，把 `"en"` 换成你的语言代码（BCP-47，例如 `ja`、`fr`、`de`、`ru`、`es`、`it`）。
3. 只改第三个字段（翻译文本）；`key` 不要动。
4. 提交 PR。若只是认领/建议，可以先开 issue，选「翻译」模板：
   `.github/ISSUE_TEMPLATE/translation.yml`

## 现有语言

- `zh-Hans` 简体中文、`zh-Hant` 繁體中文、`en` English —— 官方维护，优先补齐
- 其它语言：欢迎社区认领/校对（当前少量条目只是早期占位）

## 注意

- 文案里“Minecraft 是 Mojang Synergies AB 的商标 / 非官方兼容层”等免责声明请不要删改。
- 新增语言后，可以在设置 → 通用 → 语言里选择它。
