# 平台和设备图标

图在 `PubFlow/Assets.xcassets/Platforms/`，名字按 `Platform` 的 rawValue：

| 名字 | 是什么 | 来源 |
|---|---|---|
| `platform-xhs` | 小红书 App 图标 1024² | App Store「小红书」(id741292507) 的图标，行吟信息科技 |
| `platform-dy` | 抖音 App 图标 1024² | App Store「抖音」(id1142110895)，北京抖音科技 |
| `platform-sph` | 视频号标志（白底橙色） | 使用 Remix Icon `wechat-channels` 的矢量形状，填视频号橙 #FA9D3B，白底 1024² |
| `platform-mo` | 微信 App 图标 1024²（朋友圈用） | App Store「微信」(id414478124)，腾讯 |
| `platform-wx` | 公众号图标 1024² | App Store「公众号助手」(id1116013197) 的图标，腾讯；2026-01 起的「叶片」新标 |
| `platform-x` | X App 图标 1024² | App Store「X」(id333903271)，X Corp. |
| `platform-bili` | 哔哩哔哩 App 图标 1024² | App Store「哔哩哔哩」(id736536022)，上海宽娱 |
| `glyph-xhs` `glyph-dy` `glyph-mo` `glyph-x` `glyph-bili` | 单色矢量标（模板图，随文字颜色） | simple-icons 16.39.0（CC0-1.0）：xiaohongshu、tiktok（抖音同一个标）、wechat、x、bilibili |
| `glyph-sph` | 视频号单色矢量标 | Remix Icon 4.9.1 `wechat-channels-line` |

公众号没有单色矢量标（公开图标库里都没有），要小角标时用 `platform-wx` 缩小。

App Store 图标取自 iTunes Search API 的 `artworkUrl512`，把尺寸换成 `1024x1024bb.png`。取于 2026-12-04。

这些图标仅用于识别平台，商标权仍归各公司。Simple Icons 使用 CC0。Remix Icon 使用其[自有许可](https://github.com/Remix-Design/RemixIcon/blob/master/License)，请保留适用的来源和声明。

**设备**不放图，直接用 SF Symbols：`macmini`、`ipad`、`iphone`（还有 `macbook`、`desktopcomputer`）。用 `Image(systemName:)`，跟着系统字号和深浅色走。
