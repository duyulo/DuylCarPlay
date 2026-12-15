# DuylCarPlay

[English](README.en.md) · **简体中文** · [项目与协议说明](DUYLCARPLAY.md) · [源码构建](SOURCE-BUILD.md) · [版本记录](CHANGELOG.md)

DuylCarPlay 是 Duyl 自用的 iPhone 直连 CarPlay App：不加盒子、不加中继设备，iPhone 本身同时扮演无线 CarPlay 车机和百度 CarLife 手机端，把 CarPlay 画面经 USB 有线送进只支持有线百度 CarLife 的原厂车机。

目标车机：第十一代思域（Alpine 车机 `01.000.330`），仅有线百度 CarLife，数据口为前排左侧 USB。当前版本 **1.8.3（build 66）**，Bundle ID `com.duyl.carplay`。

> 本项目是个人自用实验项目，不是通用 CarPlay 盒子方案，不保证其他车型/车机可用。底座为 [xmz28/CarWithin](https://github.com/xmz28/CarWithin)（AGPL-3.0-only），有线 CarLife 会话层对照百度 CarLife、OpenXPlay、Crelay 三个已实车验证的实现移植/校准。

## 工作原理

```
iPhone 加入一个 Wi-Fi（行车记录仪热点即可，无需互联网，移动数据照常）
        │  无线 CarPlay 会话在本机建立（Wi-Fi 只是让 iOS 愿意开无线 CarPlay）
        ▼
DuylCarPlay 拿到 CarPlay 视频/触控
        │  USB 有线直连车机，ExternalAccessory 协议 com.baidu.CarLifeVehicleProtocol
        │  自实现 MFiSAP / iAP2 配件认证，之后走百度 CarLife 有线协议
        ▼
思域车机打开百度 CarLife → 显示 CarPlay，触控回传
```

要点：

- **数据走 USB，车机不需要连 Wi-Fi。** Wi-Fi 只负责让手机端的无线 CarPlay 会话成立；画面、触控都经有线 CarLife 通道。
- **音频**：CarLife 不带音频，声音留在 iPhone，经蓝牙到车机（蓝牙/PCM 音频为实验项）。
- **MFi 身份**：配件认证需要一套 MFi 身份三件套（`certificate.p7b` + `leaf.cer` + `private.x963`）。身份文件不入仓库：云构建经 GitHub Actions secrets 注入 `App/BundledIdentity/`，或在 App 内经文件共享 `Documents/IdentityImport` 导入钥匙串。没有合法身份，实车联调跑不起来。

## 当前状态

- **内帧头 type 字段已通**：CarLife 内帧头第二字段是 type 不是时间戳——应答帧（MATCH 等）写 `type=2`，主动帧写 `type=3`（例外：metadata `0`、FEATURE_CONFIG `1`、AUTHEN_RESULT `2`）。此前一直写 `0`，车机只重复发版本帧（98305）不推进握手；改对后握手推进。这是本项目卡了最久的一个点，细节见 [DUYLCARPLAY.md](DUYLCARPLAY.md)。
- **三会话层 + 自动切换**：App 内置百度 CarLife / OpenXPlay / Crelay 三套会话层实现。设置里「会话层」默认**自动**：连不上自动切下一层（百度→OpenXPlay→Crelay，上次成功层优先），也可手动固定一层（重启生效）。诊断自动矩阵与 type 模式已于 1.8.3 删除，type 写法固定为三家一致的正确值。
- 1.7.1 起补 98307/98343 兜底（FG+MODULE 每轮握手发一次）；1.7.2 补 statistic 链与 DATA_SUBSCRIBE（0x18043）应答。
- 每版发布前先跑模拟车机完整握手自验证 + IPA 核对（包名/版本/身份三件套），全 PASS 才上实车。模拟通过不等于实车通过，实车结论以车机日志为准。

## 使用方法

1. **装 App**：用侧载工具签名安装 IPA（云构建产出未签名包，见 [SOURCE-BUILD.md](SOURCE-BUILD.md)）。覆盖更新沿用同一 Bundle ID，保留 Wi-Fi 预设与设置。
2. **连 Wi-Fi**：iPhone 加入行车记录仪（或任意）Wi-Fi 热点，移动数据保持可用。在 App「Wi-Fi 与网络」保存该 Wi-Fi 预设，主页预设行会显示一致性状态。
3. **插 USB**：数据线插思域前排**左侧** USB 口（数据口；右侧口只充电）。
4. **选输出**：App 设置「当前输出」选 **CarLife 有线（USB）**（菜单第一项，默认即此项）。
5. **启动**：点「启动 CarPlay」，车机上打开百度 CarLife。握手推进后车机显示 CarPlay 画面，可触控。
6. **看日志**：出问题导出诊断日志，日志里有会话层尝试/切换记录与车机命令 id。连接成功时主页有绿色横幅提示。

常见卡点：

- 车机只重复版本帧、不出画：自动会话层会逐层切换；三层均未连通时看日志里每层的失败判定。别改 Wi-Fi，数据不在 Wi-Fi 上。
- 插线无反应：确认插的是左侧数据口、线能传数据；换口/换线先于改设置。
- CarPlay 起不来：确认 iPhone 已加入 Wi-Fi 且预设一致；无线 CarPlay 会话不成立时有线端没有画面可送。

## 构建

GitHub Actions `xcode-27` runner 编译未签名 IPA（本地 Mac Xcode 版本不够时走云构建），身份三件套经 secrets 注入。本地构建与身份导入见 [SOURCE-BUILD.md](SOURCE-BUILD.md)。

## 许可

AGPL-3.0-only，见 [LICENSE](LICENSE)。第三方组件与来源见 [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt)、`LICENSES/`、`ThirdParty/` 及 App 内各 `*-LICENSE.txt`。私有自测使用；对外分发或提供网络服务须按 AGPL 提供对应源码。
