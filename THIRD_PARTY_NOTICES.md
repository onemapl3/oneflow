# 第三方代码和素材

本清单记录源码所用的组件及取得方式。各项目的版权和许可保留。发布二进制包时，还要按实际链接和打包的版本附上相应声明。

## 手机自动化

| 组件 | 版本、用途和来源 | 许可 |
|---|---|---|
| [Poki](https://github.com/JosssphZhou/poki/tree/aad24605237f0f4a39c6d572addb413c5774de2d) | `aad24605`，PokiCore、PokiLoopback、键盘、原生服务、启动器接口、提示词和改写代码。复制范围、改动与补丁详见[原始记录](apps/ios/Vendor/Poki/NOTICE.md) | [AGPL-3.0-only](apps/ios/Vendor/Poki/LICENSE)，版权归 Poki 各贡献者 |
| PokiLauncher | 同一 Poki 版本，构建脚本从上游取源码并应用本仓库的三份补丁。此处未分发静态库 | AGPL-3.0-only；另见 [iOS Rust 依赖清单](LICENSES/PokiLauncher.md)和 [AWS-LC 声明](LICENSES/AWS-LC.txt) |
| [idevice](https://github.com/jkcoxson/idevice/tree/89702099f4d7552f704f93b4526756abda319ceb) | `89702099`，Poki 构建脚本应用其补丁的设备通信库 | [MIT](LICENSES/idevice.txt)，Jackson Coxson |

OneFlow 将上述组件集成到应用中。此快照的整理日期为 2026-12-16。上游的其他说明见 [Poki 第三方声明](https://github.com/JosssphZhou/poki/blob/aad24605/THIRD_PARTY_NOTICES.md)。本项目的商店分发附加许可不适用于上述第三方代码。

## 模型和 Mac 工具

| 组件 | 用途 | 许可 |
|---|---|---|
| [PiSwift](https://github.com/xibbon/PiSwift/tree/f8696524cf41ca0a7f42f5b230eafa443daececd) | PiSwiftAgent、PiSwiftAI，以及本地改写的 [PiSwiftLogin](apps/ios/Vendor/PiSwiftLogin/NOTICE.md) | [MIT](LICENSES/PiSwift.txt)，Mario Zechner。另保留[登录代码的许可](apps/ios/Vendor/PiSwiftLogin/LICENSE) |
| [MacPaw/OpenAI](https://github.com/MacPaw/OpenAI) | PiSwift 依赖 | [MIT](LICENSES/OpenAI.txt) |
| [SwiftAnthropic](https://github.com/jamesrochabrun/SwiftAnthropic/tree/4f9e21b) | PiSwift 依赖 | 上游 README 标为 MIT，该版本未提供独立许可文件 |
| [Apple Swift 组件](https://github.com/apple)、[Swift Server 组件](https://github.com/swift-server) | 依赖解析包含 async-http-client、SwiftNIO、Swift Crypto、Swift Collections、Swift Argument Parser 等，名称、版本和源码地址逐项列在 [Swift 锁文件](apps/ios/Package.resolved) | 各包根目录的许可均为 [Apache-2.0](LICENSES/Apache-2.0.txt)，内部第三方声明依各包保留 |
| [SweetCookieKit](https://github.com/steipete/SweetCookieKit/tree/10d08f07a24621cb3534a227d501685e29705c2a) | Mac 登录导入工具，版本见[锁文件](ops/mac-publisher/logins/Package.resolved) | [MIT](LICENSES/SweetCookieKit.txt)，Peter Steinberger |
| [agent-browser](https://github.com/vercel-labs/agent-browser) | Mac 构建时读取 `0.27.0`，随 Mac 包附许可证 | [Apache-2.0](LICENSES/Apache-2.0.txt) |

独立发布脚本可调用外部 ego-browser、[Mika](https://github.com/wangzan101/Mika) 和第三方应用。仓库不附带这些程序。Apple 的 SDK、SF Symbols、系统组件及第三方服务按各自条款使用。

## 图标和名称

- [平台图标来源表](apps/ios/PubFlow/Brand/README.md)列出了每个文件的来源。小红书、抖音、微信、公众号助手、X、哔哩哔哩的 App Store 图标仅用于识别发布目标。相关图像版权及商标归各权利人，本项目不对它们授予许可。
- [Simple Icons 16.39.0](https://github.com/simple-icons/simple-icons/tree/16.39.0) 的单色图形按 [CC0-1.0](https://creativecommons.org/publicdomain/zero/1.0/) 提供，商标权另计。
- 视频号图形来自 [Remix Icon](https://github.com/Remix-Design/RemixIcon) 的 `wechat-channels` 与 `wechat-channels-line`，前者作了着色和位图转换。适用 [Remix Icon License](https://github.com/Remix-Design/RemixIcon/blob/master/License)，不纳入源码授权。
- OneFlow 名称、叶子图标和菜单栏标识也不随代码授权，见[品牌说明](LICENSING.md)。
