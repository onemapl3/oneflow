# OneFlow

OneFlow 是 iPhone、iPad 和 Mac 上的照片整理与多平台发布工具。你可以在 iPhone 上整理照片，再把发布稿交给自己配对的设备。

部分发布流程通过浏览器和手机自动化操作第三方平台，并非平台官方接口；平台可能限流、封禁账号，或改版后导致流程失效。请先了解平台规定，并用测试账号试运行。

源码采用 GNU AGPL-3.0-only。OneFlow 名称和叶子图标不随代码授权；衍生项目请使用自己的名称和图标。

这份源码包含 iPhone、iPad 和 Mac Catalyst 客户端、发布自动化和可自建的中转服务。它保留了 Poki 手机自动化和网络扩展。商店版需要另行构建和核验。这里没有官方服务地址、共享登录、签名证书或可直接安装的测试包。

自动发布前请核对目标账号、内容和可见范围。模拟器可以检查界面，无法验证真实账号的发布效果。

## 在模拟器打开

使用 Apple 芯片的 Mac、完整版 Xcode、XcodeGen、Rust 工具链和 iOS 26.1 或更新的模拟器。首次构建要从上游获取依赖。设备和模拟器的 Rust 目标都要装好。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
cd apps/ios
./scripts/poki-launcher.sh
xcodegen generate
mkdir -p PubFlow.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
cp Package.resolved PubFlow.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/
xcodebuild -project PubFlow.xcodeproj -scheme PubFlow -configuration Debug \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  -onlyUsePackageVersionsFromResolvedFile ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  CODE_SIGNING_ALLOWED=NO build
```

用 Xcode 打开生成的 `PubFlow.xcodeproj`，选 `PubFlow` 和一台 iPhone 模拟器，按运行。首次启动不用登录或连接中转。`PubFlow` 是工程内部名称。

原生库默认在 `~/Projects/.deps/poki-native` 构建。自定义目录时，请给脚本和 Xcode 构建设置传入同一 `POKI_DIR`。编译 Mac 版还需 Node.js 和 npm，用来提取固定版本的 agent-browser。

安装到自己的真机前，把 `org.example.oneflow` 及对应的 iCloud 容器统一替换成自己注册的标识，分别配置 App 和网络扩展签名，以及 CloudKit 和推送能力。请使用自己的品牌。生成工程后对工程配置的长期修改应写回 `project.yml`。

## 配对和自建中转

可以用局域网配对，也可以自建中转。手机从配对码所在的二维码或手动填写的地址识别服务器。测试中出现的 `.invalid` 域名不能提供服务。配对令牌、模型密钥和服务器私钥都要保存在仓库外。使用远程服务时，发布稿、媒体以及经该服务转发的模型请求可能经过服务器，只使用你信任的服务。

在仓库根目录运行下列命令，可以用临时目录和随机凭据验证配对、断点续传和跨设备同步。需要 Python 3 和支持 `fetch` 的新版 Node.js。测试使用本机回环地址，配对测试使用端口 18096。

```sh
python3 ops/tests/relay_pairing_test.py "$PWD"
python3 ops/tests/relay_space_test.py
```

自建步骤见 [中转服务](ops/relay/README.md)。发布机有能力实际发帖。启用前先检查配置并确认账号。

## 许可

本仓库代码采用 GNU Affero General Public License 第 3 版（`AGPL-3.0-only`），权利人原创部分另有 Apple App Store 和 TestFlight 分发附加许可。见 [许可全文](LICENSE) 和[许可范围与附加许可](LICENSING.md)。第三方代码、素材分别适用[各自条款](THIRD_PARTY_NOTICES.md)。OneFlow 名称和叶子图标不随源码授权。

分享源码前先运行 `python3 tools/check-source.py`，检查结果和范围见命令输出。对新增图标要逐张检查来源、内容和元数据。
