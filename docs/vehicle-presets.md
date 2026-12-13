# 车型预设包规范 v1

CarWithin 支持导入外部 `.cwprofile`（UTF-8 JSON）车型预设包，无需修改或重新编译 App，即可复用内置引擎或通过声明式报文模板连接兼容的局域网投屏仪表。

## 导入、使用与管理

1. 在「设置 → 车型预设」选择「从文件导入」、输入公开 GitHub 仓库链接，或扫描含有该 GitHub 链接的二维码。
2. 核对弹窗中显示的档位名称、修订号、协议引擎、目标 IP 与端口后确认导入。
3. 在「设置 → 当前输出」顶部选择已导入的车型（单档直接列出，分组包显示一层子菜单）。
4. 在「设置 → 车型预设」左滑任意已导入车型并点「删除」可移除该档；若删除的是当前选中档位，输出会自动切回「浏览器」。

## 快速制作流程

在 Windows、macOS 或 Linux 上用任意文本编辑器保存为 UTF-8 编码、后缀为 `.cwprofile` 的 JSON 文件，单文件大小上限 **32 KiB（32,768 字节）**，无需签名或压缩。可用 Python 检查 JSON 语法：

```sh
python3 -m json.tool mybrand.model.cwprofile
```

仓库提供四份可直接参考的示例：
- [单档内置引擎示例](../Examples/VehiclePresets/carwithin.ninebot-five.cwprofile)（引用内置九号 5 寸引擎）
- [分组包示例](../Examples/VehiclePresets/carwithin.ninebot-group.cwprofile)（同一分组下包含多个子档）
- [九号 5 寸声明式协议示例](../Examples/VehiclePresets/example.ninebot-five-declared.cwprofile)（UDP 控制心跳 + H.264 重编码分片，已实车出画验证）
- [TCP 控制 + UDP JPEG 模拟仪表示例](../Examples/VehiclePresets/example.declared-jpeg.cwprofile)（TCP 握手协商尺寸 + UDP JPEG 分片校验）

---

## 顶层结构

### 1. 单档预设包

```json
{
  "schemaVersion": 1,
  "id": "mybrand.model-five",
  "revision": 1,
  "name": "我的 5 寸仪表",
  "engine": "ninebot-five-v1",
  "address": "192.168.1.1",
  "experimental": false
}
```

| 字段 | 类型 | 必填 | 约束与说明 |
| --- | --- | --- | --- |
| `schemaVersion` | 整数 | 是 | 固定为 `1`。 |
| `id` | 字符串 | 是 | 匹配 `^[a-z0-9][a-z0-9.-]{2,79}$`（3–80 个小写字母、数字、`.` 或 `-`，首字符为小写字母或数字）。建议带发布者前缀。单档文件名须为 `<id>.cwprofile`。 |
| `revision` | 整数 | 是 | 正整数（`>= 1`）。更新已有档位时必须递增，且保持 `id` 与 `engine` 不变。 |
| `name` | 字符串 | 是 | 输出菜单显示名称，去除首尾空白后非空，最长 60 个字符。 |
| `engine` | 字符串 | 是 | 见下表「支持的协议引擎」。 |
| `address` | 字符串 | 是 | 仪表标准点分十进制私有 IPv4 地址（`10.x.x.x`、`172.16–31.x.x` 或 `192.168.x.x`），末段不能为 `0` 或 `255`，且运行时不能与 iPhone 本机地址相同。 |
| `controlPort` | 整数 | 按引擎 | `declared-jpeg-v1` 必填（`1–65535`）；内置九号引擎必须省略。 |
| `videoPort` | 整数 | 按引擎 | `declared-jpeg-v1` 必填（`1–65535`）；内置九号引擎必须省略。 |
| `sourceCanvas` | 对象 | 否 | `{"width": 960, "height": 480}`，仅 `declared-jpeg-v1` 可设。指定本机 CarPlay 渲染画布尺寸：宽高均为 `320–3840` 的偶数，总像素 `<= 3840×2160`。省略时默认 `800×480`。本机 CarPlay 源固定以 30 FPS H.264 生成，再由输出端按仪表帧率发送。 |
| `experimental` | 布尔 | 否 | `true` 自动附加「（实验）」后缀，`false` 移除该后缀；省略时保留 `name` 原文。 |
| `updateRepository` | 字符串 | 否 | 形如 `https://github.com/owner/repo` 的公开仓库地址（无尾部路径或斜杠）。用于让本地文件导入的预设后续也能通过该仓库检查更新。 |
| `protocolRules` | 对象 | 按引擎 | `declared-jpeg-v1` 必填；其他引擎必须省略。 |

### 2. 分组预设包

一个 `.cwprofile` 文件可打包同一系列的多个尺寸或型号，文件名须为 `<顶层 id>.cwprofile`：

| 字段 | 类型 | 必填 | 约束与说明 |
| --- | --- | --- | --- |
| `schemaVersion` | 整数 | 是 | 固定为 `1`。 |
| `id` | 字符串 | 是 | 包级 ID，规则同单档 `id`（发布附件名为 `<id>.cwprofile`）。 |
| `groupName` | 字符串 | 是 | 输出菜单中的分组子菜单标题，非空且最长 60 个字符。 |
| `profiles` | 数组 | 是 | 包含 `1–30` 个完整的单档预设对象；各子档 `id` 互不重复且全局唯一，各自独立维护 `revision`。 |

---

## 支持的协议引擎

| `engine` 值 | 用途与允许的参数 |
| --- | --- |
| `ninebot-five-v1` | 调用内置九号 5 寸引擎，仅填 `address`（不能设端口、`sourceCanvas` 或 `protocolRules`）。 |
| `ninebot-seven-v1` | 调用内置九号 7 寸引擎，仅填 `address`。 |
| `declared-jpeg-v1` | 通用声明式协议解释器。支持 **TCP 或 UDP 控制通道**，以及 **UDP 视频分片输出**（可选 JPEG 转码、指定码率 H.264 Baseline 重编码、或本机 H.264 直传）。 |

---

## 声明式协议规则（`protocolRules`）

### 1. 顶层字段

| 字段 | 类型 | 必填 | 约束与说明 |
| --- | --- | --- | --- |
| `version` | 整数 | 是 | 固定为 `1`。 |
| `start` | 数组 | 是 | `0–6` 个启动收发步骤（`Exchange`）。当配置了 `heartbeat` 时，`start` 允许为空数组 `[]`；未配置 `heartbeat` 时至少需要 1 步。 |
| `heartbeat` | 对象 | 否 | `{"intervalMilliseconds": 1000, "exchange": { ... }}`。间隔范围 `500–30000` 毫秒。 |
| `end` | 对象 | 否 | 停止投屏时尝试发送一次的 `Exchange` 步骤。 |
| `udpControl` | 布尔 | 否 | 默认 `false`（使用 TCP 连接 `controlPort`）。设为 `true` 时使用 UDP 绑定并发送至 `controlPort`（视频 UDP 套接字同时绑定本地 `videoPort`）；若 `heartbeat.exchange.reply` 有定义，仅在最近 4 秒内收到匹配心跳应答时才发送视频帧。 |
| `coalesceStartWrites` | 布尔 | 否 | 仅 TCP 控制有效。设为 `true` 时，`start` 中前面无需等待 `reply` 且 `waitMilliseconds` 为 0 的步骤会与下一步合并为同一次 TCP 写入。 |
| `startTimeoutMilliseconds` | 整数 | 否 | 启动握手单步读取超时，范围 `1500–8000` 毫秒，默认 `1500`。 |
| `output` | 对象 | 是 | `{"width": 800, "height": 480, "fps": 10}`。默认输出画面尺寸与目标帧率：宽高 `160–1920`，总像素 `<= 1920×1080`，帧率 `1–30`。 |
| `displayReply` | 对象 | 否 | 从 `start` 第 `step` 步（从 0 起）的应答报文中动态读取输出宽高与帧率，见下文。 |
| `h264Bitrate` | 整数 | 否 | 范围 `100000–12000000`（bps）。设置后输出 H.264 Baseline 视频流（每 0.5 秒至少一个关键帧，支持叠加 BMS 卡片）。省略且未开直传时默认输出有界 JPEG。 |
| `passthroughH264` | 布尔 | 否 | 设为 `true` 时直接转发本机 CarPlay 生成的 Annex-B H.264 访问单元（不经过重编码，不叠加 BMS 卡片）。 |
| `repeatKeyframe` | 布尔 | 否 | 设为 `true` 时关键帧重复发送一次（共 2 份），降低 UDP 丢包导致的花屏时间。 |
| `initialSequence` | 整数 | 否 | 视频帧序号 `frame` 的初始值（32 位无符号整数），默认 `0`。 |
| `chunkBytes` | 整数 | 是 | 每个 UDP 视频数据报携带的最大视频负载字节数，范围 `256–1452`。 |
| `frameLimit` | 整数 | 是 | 单帧最大字节数：JPEG 模式范围 `1024–131072`（128 KiB），超出时自动降低质量重压或跳过该帧；H.264 模式（设置 `h264Bitrate` 或 `passthroughH264: true`）范围 `1024–2097152`（2 MiB）。 |
| `packetHeader` | 字符串数组 | 是 | 每个 UDP 分片头部的模板项列表（最多 24 项）。 |
| `packetTrailer` | 字符串数组 | 否 | 每个 UDP 分片尾部的模板项列表（最多 32 项）。`头部字节数 + chunkBytes + 尾部字节数` 必须 `<= 1472`。 |

### 2. 控制收发步骤（`Exchange`）与应答匹配（`Reply`）

每个 `Exchange` 对象支持：
- `sendHex`：固定十六进制字节串（可含空格，最长 512 字节）；当提供 `sendTemplate` 时可填空字符串 `""`。
- `sendTemplate`：可选字符串数组（最多 32 项，编译后总长 `<= 512` 字节），优先级高于 `sendHex`。
- `waitMilliseconds`：可选，本步完成后的等待时间（`0–1000` 毫秒）。
- `reply`：可选应答校验规则。

`Reply` 对象字段：

| 字段 | 类型 | 必填 | 约束与说明 |
| --- | --- | --- | --- |
| `bytes` | 整数 | 是 | 期望的应答字节数（`1–512`）。配合 `minimumBytes: true` 时表示最小总字节数。 |
| `prefixHex` | 字符串 | 是 | 应答开头必须匹配的十六进制前缀（非空，长度 `<= bytes`）。 |
| `suffixHex` | 字符串 | 否 | 应答末尾必须匹配的十六进制后缀（长度 `<= bytes`）。 |
| `minimumBytes` | 布尔 | 否 | 默认 `false`（要求应答长度严格等于 `bytes`）；设为 `true` 时允许应答长度 `>= bytes`。 |
| `match` | 数组 | 否 | 最多 8 项 `{"offset": 7, "hex": "20"}`，要求应答在指定 0 基偏移处精确匹配给定十六进制字节（`offset + hex字节数 <= bytes`）。适合跳过动态长度字段后匹配命令字。 |
| `counterOffset` | 整数 | 否 | 在 `offset`（`0 <= offset <= bytes - 4`）处按 4 字节小端读取无符号计数，要求与当前发送的控制计数 `controlCounter` 之差 `< 4`（按 32 位无符号回绕计算）。 |
| `lengthField` | 对象 | 否 | 仅 TCP 控制可用（`udpControl` 不能为 `true`），用于按长度前缀拆包读取流式 TCP 应答并自动跳过前面不匹配的其他帧，直至命中当前 `Reply` 或超时。 |

`lengthField` 对象结构：
```json
"lengthField": {
  "headerBytes": 7,
  "offset": 3,
  "bytes": 4,
  "bigEndian": true,
  "adjustment": 0
}
```
- `headerBytes`：固定帧头长度（`1–64`，且 `<= reply.bytes`）。App 先读取 `headerBytes` 字节。
- `offset` / `bytes` / `bigEndian`：在帧头内读取长度字段的位置与位宽（`bytes` 支持 `1`、`2` 或 `4`，`offset + bytes <= headerBytes`）。
- `adjustment`：可选整数（`-64–64`，默认 `0`）。后续仍需读取的负载字节数计算为 `读取到的长度值 + adjustment`（结果须在 `0–512`，整帧不超过 `576` 字节）。若协议长度字段本身包含帧头长度，可将 `adjustment` 设为 `-headerBytes`。

### 3. 动态尺寸协商（`displayReply`）

```json
"displayReply": {
  "step": 0,
  "widthOffset": 2,
  "heightOffset": 4,
  "fpsOffset": 6,
  "bigEndian": true
}
```
- `step`：`start` 中带有 `reply` 的步骤索引（从 0 起）。
- `widthOffset` / `heightOffset`：各占 2 字节，按 `bigEndian` 解析出宽高。
- `fpsOffset`：可选，占 1 字节；省略时沿用 `output.fps`。
- 解析出的宽高与帧率仍须满足 `output` 的安全范围（`160–1920`、总像素 `<= 1920×1080`、`1–30` FPS）。

### 4. 报文模板语法（`sendTemplate`、`packetHeader`、`packetTrailer`）

每个模板元素为字符串，支持以下形式：
1. **固定十六进制字面量**：`"hex:CA FE 01"`（忽略空格，偶数个十六进制字符）。
2. **动态整数字段**：`"<位宽>:<字段>"`，或带常数加数 `"<位宽>:<字段>+<加数>"`（`<加数>` 为 `0–65535` 的非负整数，例如 `"u32be:chunkBytes+20"`、`"u16be:chunkIndex+1"`）。
3. **带起始偏移的当前报文累加和**：`"u8:packetSum8"`（从第 0 字节起）或 `"u8:packetSum8@<偏移>"`（跳过前 `<偏移>` 字节，`<偏移>` 范围 `0–512`，例如 `"u8:packetSum8@2"`）。

支持的 `<位宽>`：`u8`（1 字节）、`u16be`（2 字节大端）、`u16le`（2 字节小端）、`u32be`（4 字节大端）、`u32le`（4 字节小端）。App 会在导入时校验字段最大可能值加上 `<加数>` 是否会超出所选位宽（32 位回绕计数字段除外）。

| 字段名 | 适用范围 | 值说明 |
| --- | --- | --- |
| `counter` | 控制模板 | 控制发送计数（启动期间为 `0`，每次心跳发送前递增 1）。 |
| `year` | 控制模板 | 当前本地年份后两位（`year % 100`，`0–99`）。 |
| `fullYear` | 控制模板 | 当前本地四位年份（如 `2026`，需 `u16` 或 `u32`）。 |
| `month` / `day` / `hour` / `minute` / `second` | 控制模板 | 当前本地月（`1–12`）、日（`1–31`）、时（`0–23`）、分（`0–59`）、秒（`0–59`）。 |
| `frame` | 视频头/尾 | 视频帧序号（从 `initialSequence` 开始，每发一帧加 1）。 |
| `packet` | 视频头/尾 | UDP 数据报连续递增序号（从 `0` 开始，每发一个分片加 1）。 |
| `timestamp` | 视频头/尾 | 毫秒时间戳（32 位截断）：H.264 模式下为自本次连接建立起的相对毫秒数；JPEG 模式下为 Unix 毫秒时间戳。 |
| `timestampExtension` | 视频头/尾 | `(timestamp & 1023) \| 1024`（范围 `1024–2047`，需 `u16` 或 `u32`）。 |
| `marker` | 视频头/尾 | 当前帧最后一个分片为 `160`（`0xA0`），其余分片为 `32`（`0x20`）。 |
| `pictureFlags` | 视频头/尾 | 按位组合：关键帧 `1` / 非关键帧 `2`，首分片或 `16`（`0x10`），末分片或 `8`（`0x08`）。 |
| `offset` | 视频头/尾 | 当前分片在整帧数据中的起始字节偏移（从 `0` 开始）。 |
| `frameBytes` | 视频头/尾 | 当前整帧编码数据的总字节数。 |
| `chunkBytes` | 视频头/尾 | 当前分片实际携带的视频负载字节数。可配合 `+<加数>` 表示含固定头部/尾部的长度。 |
| `chunkIndex` | 视频头/尾 | 当前分片序号（从 `0` 开始；如需从 `1` 开始可写 `chunkIndex+1`）。 |
| `chunkCount` | 视频头/尾 | 当前帧切分出的总分片数。 |
| `sum8` | 视频头/尾 | 仅针对当前视频分片负载（不含头尾）的 8 位无符号累加和。 |
| `crc16CCITT` | 视频头/尾 | 仅针对当前视频分片负载的 CRC-16/CCITT-FALSE（初值 `0xFFFF`，多项式 `0x1021`）。 |
| `frameCRC16Modbus` | 视频头/尾 | 针对当前整帧视频负载的 CRC-16/MODBUS（初值 `0xFFFF`，反射多项式 `0xA001`）。 |
| `packetSum8` / `packetSum8@N` | 控制与视频头/尾 | 对当前报文在该字段之前已写入字节（从第 `N` 字节起，默认 `0`）计算的 8 位无符号累加和。放在 `packetTrailer` 时覆盖 `packetHeader + 当前视频分片 + 该字段之前的尾部字节`。 |

---

## 当前能力边界与限制

制作预设前请确认目标仪表协议是否落在以下边界内：
1. **不支持自定义脚本或加密认证运行时**：引擎仅执行上述声明式收发与字节拼装，不支持动态挑战应答签名、私有加密握手、自定义压缩或脚本逻辑。
2. **传输协议范围**：控制通道支持单条 TCP 连接或单端口 UDP 收发；视频通道仅支持无重传状态的单向 UDP 数据报分片（总长 `<= 1472` 字节）。不支持通过预设自定义 KCP 会话、TCP 视频流或 WebSocket。
3. **编解码范围**：仅支持有界 JPEG、H.264 Baseline 重编码与本机 H.264 直传，不支持 H.265 仪表转码或私有图像编码。
4. **画布与触控**：`sourceCanvas` 在启动本机 CarPlay 时生效，尚不支持根据仪表握手回包动态更改已启动的 CarPlay 源画布尺寸；声明式预设仅单向输出画面，不接收仪表触控回传，也不提供车载音频通道。

需要超出上述范围的传输协议、加密握手或编解码器时，请按 [贡献指南](../CONTRIBUTING.md) 提交独立的 App 引擎代码与自动化测试。

---

## 在 GitHub 发布与 OTA 更新

1. 将文件命名为 `<顶层 id>.cwprofile`，作为附件上传到公开 GitHub 仓库的正式 Release（非 Draft、非 Pre-release）。
2. 用户可输入 `github.com/owner/repo`、`github.com/owner/repo/releases`、`github.com/owner/repo/releases/latest` 或具体标签页 `github.com/owner/repo/releases/tag/<tag>`。
3. App 先查询仓库的 GitHub Latest Release；若其中没有 `.cwprofile` 附件，则按顺序查找最近 15 个 Release 中的正式发布。同一 Release 含多个预设附件时由用户选择。下载时强制校验 GitHub API 返回的附件大小与 `sha256:` 摘要。
4. 「自动更新车型预设」默认开启，App 在前台空闲且未运行 CarPlay 时，每 24 小时对每个来源包最多自动检查一次：
   - 仅更新本地已保留的子档（用户已左滑删除的子档不会被自动恢复）；
   - 要求新包对应档位的 `revision` 严格大于本地版本，且来源仓库、包 ID 与 `engine` 一致；
   - **安全门禁**：若新版本修改了 `address`、`controlPort`、`videoPort` 或 `protocolRules`，自动更新会跳过该档，须由用户在「设置 → 车型预设」点选该档并点「检查预设更新」，在弹窗看清变更后手动确认。

---

## 本地校验命令

在仓库根目录可在 macOS 上运行预设解析、OTA 校验与声明式回环测试：

```sh
swiftc -parse-as-library \
  App/{VehiclePreset,VehiclePresetDownload,DeclaredJPEGProtocol,TailingSocket,TailingProtocol,TailingDisplayProfile,Zeeho62MediaSize,NinebotUDPSocket}.swift \
  Sources/TDSCarKitCore/{Binary,Localization}.swift \
  Tools/VehiclePresetSmoke.swift -o /tmp/carwithin-vehicle-presets
/tmp/carwithin-vehicle-presets
```
