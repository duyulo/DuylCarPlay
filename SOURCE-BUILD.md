# 源码构建说明 / Build from source

## iOS

公开 iOS 版本 **1.1.2（构建 26）** 对应 `v1.1.2` 标签。应用版本与构建号来自 `App/Info.plist`。 [iOS 源码标签](https://github.com/xmz28/CarWithin/tree/v1.1.2) · [iOS 发布与源码附件](https://github.com/xmz28/CarWithin/releases/tag/v1.1.2)

需要 Xcode，最低部署目标为 iOS/iPadOS 16.0。项目包含中英文界面资源、浏览器接收页、支持名单资源及完整第三方许可。请从同一版本的标签或源码附件构建，不混用其他版本的 Swift 文件和资源。

```sh
python3 Tools/generate_project.py
xcodebuild -project TDSCarKit.xcodeproj -scheme TDSCarKit \
  -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO \
  -derivedDataPath build/source
```

若要编入发布包所带的 CarLink 直连组件，构建前按 [CarLink 构建说明](docs/carlink-direct.md#本地构建)生成 iPhone arm64 静态库。

用于自己的设备时，在 Xcode 设置自己的开发团队与 Bundle ID 并签名。生成脚本保留本地选择，也可用 `TDS_DEVELOPMENT_TEAM` 与 `TDS_BUNDLE_IDENTIFIER` 配置。源码的开发团队为空，不包含 Apple 签名材料。

### MFi 配件身份 / MFi accessory identity

普通编译、界面开发和模拟协议测试可直接使用源码。本机 CarPlay 实车联调需要有权使用的有效 MFi 配件身份。官方开发入口是 [Apple MFi Program](https://mfi.apple.com/)。有真机联调需求的贡献者也可联系项目维护者确认可用的测试材料与授权范围。

本项目维护者构建时沿用 [CarWithin v1.0.10 官方 IPA](https://github.com/xmz28/CarWithin/releases/tag/v1.0.10) 使用的身份资源。源码与源码压缩包均不附这些文件。配件身份用于 CarPlay 配件认证，iOS 安装签名需另行完成。

持有已授权的测试身份后，将同一套 `certificate.p7b`、`leaf.cer` 和 `private.x963` 放入本地 `App/BundledIdentity/`，再运行上面的工程生成和构建命令。也可通过 `Documents/IdentityImport` 与启动参数 `--import-mfi-identity` 导入钥匙串。请将身份材料保留在本地构建环境。

English: source-only builds support UI development and simulated protocol tests. On-device CarPlay requires an authorized MFi accessory identity. See the [Apple MFi Program](https://mfi.apple.com/) or contact the maintainer about test access. The maintainer’s binary reuses the identity resources from the official v1.0.10 IPA. To build with your authorized identity, stage the three matching files above in `App/BundledIdentity/` and regenerate the project. Keep identity resources out of source control.

The combined distribution is AGPL-3.0-only. See `LICENSE`, `THIRD_PARTY_NOTICES.txt`, `LICENSES`, `ThirdParty`, `App/KCP-LICENSE.txt` and `App/ANTBMS-LICENSE.txt`.

Public unsigned builds must specify PRODUCT_BUNDLE_IDENTIFIER=com.hanlinzhou.SameDeviceCarPlayPoC. The maintainer device build uses com.xmz28.SameDeviceCarPlayPoC independently; App/Info.plist remains the sole version source.

## Android

公开 Android 版本 **1.0.7（构建 3）** 对应 `android-v1.0.7` 标签。复现 APK 时，打开该标签或源码 ZIP 中的 `android/` 项目。 [Android 构建说明](android/README.md#从源码构建) · [Android 对应源码](https://github.com/xmz28/CarWithin/tree/android-v1.0.7/android) · [源码 ZIP](https://github.com/xmz28/CarWithin/releases/download/android-v1.0.7/CarWithin-Android-1.0.7-source.zip)
