# DuylCarPlay

Duyl 的 iPhone 直连 CarPlay App：手机连 Wi-Fi + 有线 USB 直连 2023 款混动思域 Alpine 车机（仅有线百度 CarLife），实现 CarPlay。

- 底座：xmz28/CarWithin（AGPL-3.0），第一版先不砍模块，验证云构建。
- 构建：GitHub Actions `xcode-27` runner 编译未签名 IPA，手机端侧载签名。
- MFi 身份三件套不入仓库，本地导入 Keychain。
