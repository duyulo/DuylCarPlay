# DuylCarPlay 项目说明

Duyl 自用的 iPhone 直连 CarPlay App。目标车：第十一代思域，Alpine 车机 `01.000.330`，仅支持有线百度 CarLife，数据口为前排左侧 USB。当前版本 1.7.2（build 62），Bundle ID `com.duyl.carplay`，IPA 文件名带版本号，每版必 bump 版本（小修只 bump patch）。

使用方法见 [README.md](README.md)，构建见 [SOURCE-BUILD.md](SOURCE-BUILD.md)，版本变化见 [CHANGELOG.md](CHANGELOG.md)。本文只记项目事实、协议结论与诊断状态。

## 路线（已实车证明的流程）

OpenXPlay 与 Crelay 均已在同一台车上实测跑通以下流程，DuylCarPlay 照此实现，不另发明路线：

1. iPhone 加入行车记录仪 Wi-Fi（无线 CarPlay 会话成立，移动数据照常）；
2. USB 有线直连车机左侧数据口，车机打开百度 CarLife；
3. App 以 ExternalAccessory 协议 `com.baidu.CarLifeVehicleProtocol` 接入，自实现 MFiSAP / iAP2 配件认证；
4. 认证后走百度 CarLife 有线协议，CarPlay 画面出到车机，触控回传。

车机不需要连 Wi-Fi，数据全走 USB。默认输出为 CarLife 有线；蓝牙/PCM 音频为实验项（CarLife 本身不带音频，声音默认经蓝牙）。

排除项（不要重提）：成品 CarPlay 盒子、Android 中继 + 远程 MFi（仅作备份路线，芯片采购已搁置）、社区共享 MFi 身份（永久排除）。

## 底座与三方对照

- 底座：[xmz28/CarWithin](https://github.com/xmz28/CarWithin)，AGPL-3.0-only。注意 CarWithin 本体从未实车验证过，不能与已实车证明的 Crelay/OpenXPlay 混为一谈；它只是代码底座。
- 对照实现（均实车可用，判断以它们为准，OpenXPlay 为主、Crelay 为辅）：百度 CarLife 官方 App、OpenXPlay、Crelay。三者的解密 IPA 是协议结论的来源，不靠猜。
- 许可：私有自测没问题；对外分发或提供网络服务须按 AGPL 提供对应源码。借规格、不抄代码。第三方清单见 [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt) 与 [LICENSE](LICENSE)。

## MFi 身份

- 三件套：`certificate.p7b` + `leaf.cer` + `private.x963`，配对/签名已验证。
- 不入仓库、不进聊天/记忆：云构建经 GitHub Actions secrets（`MFI_*_B64`）注入 `App/BundledIdentity/`；App 内备选经文件共享 `Documents/IdentityImport` 导入钥匙串。
- 身份用于 CarPlay 配件认证；iOS 安装签名是另一回事，侧载时另行完成。

## 协议结论：内帧头 type 2/3（已通）

卡点复盘：早期版本 MATCH 帧与 Crelay 逐字节比对一度被认为一致，91 组自动矩阵（1.6.9）全跑完无命中，车机入站只有版本帧 98305 重复（单轮 x161），写出均送达。

确证结论（对照百度 CarLife / OpenXPlay / Crelay 三家写出）：**CarLife 内帧头第二字段是 type，不是时间戳。**

| 帧类 | type |
| --- | --- |
| 应答帧（MATCH 等） | 2 |
| 主动帧 | 3 |
| metadata | 0 |
| FEATURE_CONFIG | 1 |
| AUTHEN_RESULT | 2 |

DuylCarPlay 此前恒写 0，且 91 组矩阵从未覆盖这一维。1.7.0 起按上表写（百度模式 1：MATCH `type=2` → MD_INFO `type=3`，MODULE +500ms `type=3`，单缓冲写），握手推进，type 2/3 已通。后续补齐：

- 1.7.1：98307/98343 兜底——每轮握手发一次 FG+MODULE（车机超时重发时的恢复路径）；
- 1.7.2：statistic 链 + DATA_SUBSCRIBE（0x18043）应答 65604，每轮一次防放大。

## 三会话层与自动切换

App 内置三套会话层实现，对应三个对照实现：

| # | 会话层 | 说明 |
| --- | --- | --- |
| 0 | 百度 CarLife | type 2/3、MATCH→MD_INFO、单缓冲写（当前主线） |
| 1 | OpenXPlay | 对照移植 |
| 2 | Crelay | 对照移植 |

- 自动（默认）：连不上自动切下一层——收到车机 98305 后 12 秒未推流、或 98305 重复 4 次仍未推进，判定该层失败并在 App 内停启切换（百度→OpenXPlay→Crelay，上次成功层优先）；没收到 98305（没插线/车机未开 CarLife）不切换；三层全败停下提示，不循环。
- 手动切换：设置里「会话层」可选自动/百度/OpenXPlay/Crelay，识别/调度类参数重启生效；手动固定层时不自动切换。
- 诊断自动矩阵（99 组）与 type 模式已于 1.8.3 删除：根因已确证、type 写法固定，旧诊断键一次性清理。端点插件、蓝牙外设等曾致崩溃的实验代码一并删除，绝不恢复。

## 发布规矩

1. 每版先自模拟验证：模拟车机完整握手（覆盖当版改动）+ IPA 核对（包名/版本/身份三件套大小），全 PASS 才发包实车。
2. 构建走 GitHub Actions `xcode-27`（本地 Mac Xcode 版本不够）；workflow 文件改动走浏览器批量推送，减少审批卡。
3. 实车日志一到立即解析：会话层尝试/切换、98305 是否停止、车机新命令、崩溃点；结论多方交叉验证后再定下一版。
4. 模拟通过不等于实车通过，不把 sim 结论报成实车结论。

## 仓库说明

- 私有仓库 `duyulo/DuylCarPlay`。本工作树为本地源码副本，文档改动未经批准不推送。
- 上游 CarWithin 的摩托车/BMS/浏览器投屏等模块代码仍在树内（第一版起未砍模块），但不属于本项目范围；相关上游文档已删除，说明以本文与 README 为准。
- Android 中继 + 远程 MFi 仅为备份路线，不在本仓库主线内。
