# DuylCarPlay 源码构建 / Build from source

当前版本 1.7.2（build 62），Bundle ID `com.duyl.carplay`，最低部署目标 iOS 16.0。版本与构建号以 `App/Info.plist` 为唯一来源；每版必 bump，小修只 bump patch，IPA 文件名带版本号。

## 云构建（主线）

GitHub Actions workflow `.github/workflows/build.yml`，runner `xcode-27`，push 到 `main` 或手动触发，产出未签名 IPA，手机端侧载签名安装。本地 Mac 的 Xcode 版本不足以编当前 iOS SDK 时一律走云构建。

MFi 身份三件套经 Actions secrets 注入（不入仓库）：

- `MFI_CERTIFICATE_P7B_B64`
- `MFI_LEAF_CER_B64`
- `MFI_PRIVATE_X963_B64`

workflow 解码后放入 `App/BundledIdentity/`（`certificate.p7b`、`leaf.cer`、`private.x963`）再生成工程构建。secrets 未设置时构建不带身份，只能做界面/模拟验证，实车联调跑不起来。workflow 文件本身的改动无法经连接器推送（无 workflows 权限），走浏览器批量改。

## 本地构建

需要能编当前 iOS SDK 的 Xcode：

```sh
python3 Tools/generate_project.py
xcodebuild -project TDSCarKit.xcodeproj -scheme TDSCarKit \
  -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO \
  -derivedDataPath build/source
```

工程名沿用底座的 `TDSCarKit`，产品名 `DuylCarPlay`。用于自己的设备时在 Xcode 设置自己的开发团队签名；源码开发团队为空，不含 Apple 签名材料。

## MFi 身份（本地）

实车联调需要有权使用的有效 MFi 配件身份（官方入口 [Apple MFi Program](https://mfi.apple.com/)）。持有身份后二选一：

1. 把同一套 `certificate.p7b`、`leaf.cer`、`private.x963` 放入本地 `App/BundledIdentity/`，再跑上面的生成与构建；
2. 或经 App 文件共享把三件套放进 `Documents/IdentityImport`，App 内导入钥匙串。

身份材料只留在本地构建环境/secrets，不提交仓库、不进聊天。配件身份用于 CarPlay 配件认证，iOS 安装签名需另行完成。

## 发布前自验证

每版发包实车前必须先过：

1. 模拟车机完整握手（扩展覆盖当版改动）；
2. IPA 核对：包名 `com.duyl.carplay`、版本号、身份三件套大小。

全 PASS 才发包请实车测试。模拟通过不等于实车通过。

## 许可

组合分发为 AGPL-3.0-only。见 [LICENSE](LICENSE)、[THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt)、`LICENSES/`、`ThirdParty/` 及 App 内各 `*-LICENSE.txt`。
