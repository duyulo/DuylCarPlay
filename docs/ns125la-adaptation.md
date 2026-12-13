# 新大洲本田 NS125LA（5 寸 TFT）适配记录

日期：2026-12-01 · 基线：CarWithin 1.0.6 · 状态：**实车出图通过**（iPhone 14 Pro / iOS 16.2 / NS125LA ABS 5 寸 TFT，03:52 首次出画面，连续 540 帧无断流）

## 适用车型

- 2025/2026 款 **NS125LA ABS 版**：5 寸 TFT 彩屏，亿连 CarbitLink / EasyConnection（PXC + RV）。
- **CBS 版是普通液晶仪表，没有视频通道，不适用。**
- 同族（NS150LA / NS150GX）理论同协议，未验证。

## 车机侧事实

| 项 | 值 |
|---|---|
| 热点 | `DIRECT-LA-xxxxxx` / `12345678`，车机为 Group Owner |
| 网关 | `192.168.13.1` |
| 发现 | mDNS `_EasyConn._tcp.` → 10930（iOS 上常失败，回退网关地址可用） |
| 预握手 | 10930 `0x70000010` + `{"phoneType":"Android","packageName":"com.sundirohonda.app"}` → `0x70000011 {"status":true}` |
| 反向端口 | 10922 控制×2（0x00010000 / 0x00020000）、10921 媒体、10920 视频 |
| 身份 | `0x00010010` → `0x00010011`，含 `package`、`phoneOs`、`versionCode`、`supportFunction`(回显)、`pubkey`(X.509)、`encryptedHUID`(RSA/ECB/PKCS1) |
| 附加 | `0x00010040` → `0x00010041`；`0x000103E0` → `0x000103E1` + `0x000201C0 {"isOk":true,...}` |
| 时间同步 | `0x00010450` → `0x00010451` + `{"time","currentTime","currentTimeZone","dateTime"}`，**不回会停摆** |
| 其他控制 | 未命名偶数命令按规则回 `cmd+1`（奇数/0x80 段/0x60 段/五个例外不回） |
| 媒体配置 | `0x0010` 800×480，请求 `encoder=2`、`wantFps=0`、bitRate 4194304 → 回 `0x0011`，**编码字段回 3（MediaCodec），fps 按 24** |
| 切前台 | 回完 `0x0011` 后在 10922 **P2C 通道推 `0x000201D0` SWITCH_FRONT**，车机才逐帧拉流 |
| 开流 | `0x0070` → `0x0071`；`0x0072` 逐帧拉取 |
| 帧格式 | `[4B len = 帧长][H.264 Annex-B]`（NormalMode，无时间戳；MovieMode 才有 8B 尾巴） |
| 出图前置 | **仪表必须先停在带 Wi-Fi 二维码的「手机互联」页**；停在普通车速表页时车机会照拉 540 帧但不上屏 |

## 本机侧（CarWithin）关键坑

1. **关闭音频 = 没有视频。** `CarPlayInfo.features(audio:)` 在音频关闭时抹掉 `0x10004540a00`，其中含视频能力位；iPhone 的 SETUP 连 `streams` 都不发，直接 RECORD。仪表输出现在强制 `audioEnabled = true`，声音仍走手机扬声器（日志 `AudioSessionCategory*` + `音频输出路由：Speaker`）。
2. **SWITCH_FRONT 不发就一直等帧。** 只回 `0x0011` 不发 `0x201D0`，仪表停在「等待逐帧请求」。
3. **`0x10450` 不回包就停摆。** 前两帧送完后仪表问时间，不回它就不再发 `0x72`，10 秒后超时断开。
4. **MacOS CI**：`macos-15` 已映射到 arm64 池，常抢不到机器；用 `macos-15-intel`。

## 代码映射

| 差异点 | 位置 | 实现 |
|---|---|---|
| 车型枚举/标题/尺寸/网关 | `App/MotorcycleProfile.swift` | `case sundiroNS125LA`，800×480，`192.168.13.1`，24 FPS，4 194 304 bps |
| 菜单与持久化 | `App/ReceiverViewController.swift` | rawValue 追加为 27，`menuOrder` 插在春风后，品牌组「本田」 |
| 仪表输出强制音频 | 同上 `audioRequiredForInstrument` | `audioEnabled: soundOutput != .phone \|\| audioRequiredForInstrument` |
| 协议差异开关 | `App/CfmotoOutput.swift` | `PxcProfileOptions`：包名 / phoneOs / versionCode / 指纹 / 帧尾时间戳 / 扩展位 / 0x10040 / SWITCH_FRONT / encoder 覆盖 / fps 兜底 / 通用应答 |
| 探测包名 | `App/PxcConnection.swift` `probe()` | `options.clientPackage` 优先 |
| 身份回包 | 同上 `clientInfo()` | 回显对方 `supportFunction`，带 `supportFunctionEx` |
| 0x10040 / 0x10450 / 通用 ack | 同上 `control()` | 分别回 0x10041 / 时间 JSON / `cmd+1` |
| P2C 通道与切页 | 同上 `control()` + `media()` | 记录收到 `0x00020000` 的连接，配置回包后与首帧后各发一次 `0x201D0` |
| 帧封装 | 同上 `sendH264()` | `[4B len][Annex-B]`；MovieMode 走 `appendsVideoTimestamp` |
| 媒体回包 | 同上 `media()` | 第 9 字节仅在 `supportExtendProtocol != 0` 时附加 |

旧 Profile（春风 5/6.2、700MT 等 13 个）全部走 `PxcProfileOptions.standard`，字节级行为不变。

## 实车验收日志检查点（全绿）

1. `已从内置资源载入 MFi 身份，ECDSA 自检通过`
2. `视频监听器已在端口 xxxxx 就绪` / `已解码 H.264 访问单元`
3. `探测#1 ← 0x70000011 {"status":true}`
4. `★ 仪表自报身份 {... "HUID":"..." "supportFunction":128 ...}`
5. `→ 已回 0x00010041`、`→ SN 校验通过`
6. `→ 已发 0x000201d0 SWITCH_FRONT`（两次）、`仪表请求同步时间`
7. `媒体配置 ... 回应编码字段=3 → 回 17（800×480）`
8. `第 1 帧 ... 关键帧=true 头=[00 00 00 01 27 42 00 1e]`
9. `第 540 帧 ... 已送` 持续增长 + **仪表停在手机互联页**

## 已知限制

- 触控回传（`0x00030040`，10 字节）未实现：仪表只能看，操作在手机上。
- 长时运行、反复锁屏、断网重连尚未逐项压测。
- 编码偶发 `提交 H.264 帧失败（-12903）`，自动关键帧恢复（实测 64–79 ms）。
- 仪表必须手动停到「手机互联」页，CarWithin 不能远程把它拉过去。
- 同族 NS150LA / NS150GX 未验证。
