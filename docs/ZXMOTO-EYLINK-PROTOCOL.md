# ZXMOTO 投屏协议（EYLink / EryaNet）— 从官方 Android App 逆向

来源：官方 ZXMOTO Android 1.4.5（包名 `com.zxjc`，`jadxout/sources/com/eryanet/ite/**`）。这是 500RR / 820R 仪表"手机投屏"的权威协议，手机（Android/iOS 同理）作为客户端连到仪表热点。

## 0. 网络

- 仪表 WiFi 热点：`iteAP` 或 `iteAP-xxxx`（手册提示加入该 WiFi；AP 网段 192.168.43.0/24）。
- 仪表 IP：`192.168.43.1`（Constants.SERVER_IP）。
- 镜像通道：**TCP 11111**（默认 `R2.id.bnav_enlarge_bottom_shadow=11111`），也支持 UDP 11111（Android 仅在蓝牙老设备回退时用）。
  > 本仓库的 CarWithin 实现只走 TCP 11111（BSD socket，连接失败打印 errno），不实现 UDP 回退。
- 控制消息通道：TCP 11113（默认 `TCP_PORT_MESSAGE=11113`；BLE/二维码协商可改，二维码 JSON 的 `port1`=镜像口、`port2`=控制口）。
- Android 连接时绑定本地 p2p*/wlan* 网卡（与 192.168.43.1 同网段的本地 IP）。iOS 加入该 WiFi 后默认路由即可。

## 1. 镜像帧格式（AA BB CC）

12 字节头 + payload：

```
AA BB CC <func> 00 00 00 00 <LE32 payloadLen> <payload>
```

- bytes 0..3: `0xAA,0xBB,0xCC,func`
- bytes 4..7: 全 0（从不使用）
- bytes 8..11: payload 长度，**小端 uint32**
- bytes 12..: payload

func（`Parser.Func`）：

| func | 名称 | payload |
|---|---|---|
| 0 | VIDEO_DATA | `LE32 时间戳ms` + Annex-B H.264 字节（可含 SPS/PPS/IDR 等） |
| 1 | AUDIO_DATA | 未用于投屏 |
| 4 | MIRROR_START | `LE16 min(W,H)` + `LE16 max(W,H)`（手机窗口尺寸，长边 ≤2560，奇偶不严格） |
| 5 | MIRROR_STOP | 空 |
| 6 | WIDTH_HEIGHT | `LE16 W` + `LE16 H`（手机窗口；每 2 秒重发一次） |

注意：**长度/尺寸/时间戳全部小端**（ByteUtil.intTo4Bytes/intTo2Bytes 均为 LE；解析用的 byte4ToInt/byte2ToInt 也是 LE）。旧实现用了大端，是错的。

## 2. 镜像通道连接与握手（TCP 11111）

官方 Android 在无 BLE 场景（手动连 WiFi）直接：
1. TCP connect `192.168.43.1:11111`（connect timeout 3000ms；SO_SNDBUF/SO_RCVBUF=524288，keepAlive，tcpNoDelay）。
2. 连接成功后，单独线程每 500~1000ms 发送一次 `MIRROR_START`，直到收到 `OK` 参数（最多约 15~30 次）。每次发送都重置 startTime 基准（时间戳=now-startTime）。
3. 仪表回 **13 字节** `OK` 包（ASCII `'O','K'` + 11 字节）：
   ```
   b[0..1] = 'O','K'
   b[2..3]  LE16 portraitWidth
   b[4..5]  LE16 portraitHeight
   b[6..7]  LE16 landscapeWidth
   b[8..9]  LE16 landscapeHeight
   b[10]    uint8 fps
   b[11..12] LE16 bitrate (kbps)
   ```
   四个尺寸若为奇数都要 +1（ClientDataHandler）。随后按手机方向选尺寸：竖屏用 portrait，横屏用 landscape；启动编码器（fps、bitrate*1000）。
4. 镜像通道上还可能收到：
   - `'T','P'` + 13 字节（共 15 字节）：用途未知，忽略即可（Android 也只交给 msg0，未解析）。
   - `AA BB ?? 0F` 心跳/ACK 帧：完整 12 字节头（func=0x0F=ACK，长度在 bytes8..11 LE32），随后 JSON（长度 0<len<50）：
     - 含 `"ver"`：心跳，重置 12s 超时；
     - 含 `"ack"`：ACK；
     - 含 `"timestamp"`：`{"timestamp":"<ms>"}`，仪表播放进度（用于追帧，见下）。
5. 收到 OK 后开始发送视频帧（func 0）。发送顺序：先单独发 SPS、PPS（各一帧，Annex-B），随后编码器输出的 Annex-B 帧逐帧发送。
6. 断开：可发 func 5 `MIRROR_STOP`，然后关闭连接。

## 3. 编码参数（官方 Android ScreenRecorder）

- `video/avc`，CBR（bitrate-mode=2），`bitrate = 仪表回包 kbps * 1000`，`frame-rate = 仪表 fps`，`i-frame-interval = 2s`，输入 Surface。
- 分辨率 = 回包尺寸（按屏幕方向选 portrait/landscape）。
- 每个关键帧（IDR）建议带上 SPS/PPS（Android 在起始与输出格式变化时单独发 SPS、PPS 帧），iOS VideoToolbox 输出 AVCC 需要转 Annex-B。

## 4. 追帧逻辑（可选但建议）

- `startTime` = 每次发 MIRROR_START 的时刻；VIDEO_DATA 时间戳 = `now - startTime`（ms，LE32）。
- 若收到仪表 `timestamp`（carTime）：滞后 `|ts - carTime| > 2000ms` 时进入"只发关键帧"模式（丢非关键帧并请求编码器 IDR），滞后恢复后先发一个关键帧再恢复正常发送。
- 心跳超时 12s 视为断开。

## 5. 控制通道（TCP 11113，可选）

帧格式：`'E','Y'` + `BE32 jsonLen` + `BE32 extraLen` + JSON + extra。

- 仪表→手机 JSON：`fun` 可为 `mirrorControl`（`type=="0"` 表示仪表要求停止投屏）、`closeHeart`、`funSwitch`、`active`；另有天气/导航数据。
- 手机→仪表：`{"fun":"mirror","type":"0"}`（停投屏）；时间/日期、天气、导航 JSON（本 app 只做投屏，可不发）。
- 官方基础投屏（无 BLE）不依赖控制通道；打开它只用于接收"停止投屏"指令与日志。若连接失败不影响镜像。

## 6. 旧版非权威实现（不要照抄）

- `App/EylinkOutput.swift` 现有实现：大端长度/时间戳/尺寸、控制口 11112、UDP 优先 —— 与本协议不符，需修正为以上小端 + TCP 11111 优先。
- 第三方 fork（xyq9）的 `Zx500rrOutput.swift`：TCP 1111 / 11113、无握手，实验性质，未验证。
- 其他开发者 IPA 1.0.9 用另一套 `ZxDashPacket`（LE32 type + flag + LE32 len），与官方 Android 协议不同，可靠性未知；优先按本文件实现。

## 7. 待实车确认

- 仪表热点是否有密码、是否必须先经 BLE 配对才开放 11111/11113。
- 820R（6.2 寸，可能 1280x720/1280x480 类）回包尺寸与 500RR 是否相同；实现应完全采用 OK 回包参数，只把尺寸作为 MIRROR_START 初始值。
- 实车网段：官方 Android App 假设 `192.168.43.1`，第三方 1.0.9 实现默认 `192.168.21.1`；2026-11-28 首次实测手机拿到的是 `192.168.1.2`，网关 `192.168.1.1`，因此实现改为按手机 IP 自动推导 `.1`，三种网段都要兼容。

## 7.1 首次实测问题：iOS 本地网络 ENETDOWN（2026-11-28）

真机日志（iPhone，CarPlay 本地链路正常、RTSP 7000 正常）里 EYLink 每次启动只打出两行：

```
EYLink 等待网络：未能完成操作。（Network.NWError错误50 - Network is down）
```

之后既没有“镜像通道已连接”，也没有“控制通道失败”，说明 NWConnection 一直停在
`.waiting(POSIXErrorCode(rawValue: 50))`，连 TCP SYN 都没发出。这属于 iOS 18/26 的本地网络权限已知问题：
新装 App 首次允许“查找本地网络设备”后，已授权连接仍可能返回 ENETDOWN，重启 iPhone 后才恢复
（Apple 开发者论坛 thread 768666 / 769984 / 771835、StackOverflow 79270289 均有报告）。

本实现对应的两处调整：

1. 不再设置 `requiredInterfaceType = .wifi`：目标是手机同网段私有地址，系统默认就会走 Wi-Fi；强制接口类型在
   热点没有外网时会加剧 ENETDOWN。
2. `.waiting` 状态增加可读日志（`POSIX 50 (ENETDOWN)`），并提示去 设置 → 隐私与安全性 → 本地网络 检查开关、
   重启 iPhone 后重试。

排错顺序：确认已加入仪表热点 → 检查本地网络开关 → **重启 iPhone** → 再启动 CarPlay。


## 附：官方 iOS App 侧证据（补充，2026-11-28）

官方 iOS App 的 ReplayKit 扩展 MotorMirror.appex 代码受 FairPlay 加密，但从明文导出符号 + 主 App 字符串可确认：

- iPhone 端加入的热点除老车 iteAP 外，官方 iOS App 也会用 ZXMOTO-… 前缀热点（App 内 HotspotStatus/hotspotPassword/pplyHotspotConfiguration 走 NEHotspotConfiguration，CarWithin 无法自动加入，只能手动）。
- iOS 扩展是**服务端**设计（indServerPortInRange(_:socket:retryCount:)、didAcceptNewSocket、随机 command/data 端口 + UDP 广播端口信息），与 Android v1 的直连 11111 不同，属于 EYMirror v2；v2 多字节字段为大端，且只用于官方 App ↔ 扩展之间，仪表投屏主线仍是本文件描述的 EYLink v1。
- 心跳/时间同步语义：OK 之后仪表会以 AA BB CC 0F + 8 字节 + u32 LE 长度 + JSON 发 er/ck/	imestamp；12 秒收不到 er 视为链路断开。

详见 docs/eymirror-protocol.md（含符号地址与 v2 结构体候选布局）。

## 附：第三方 1.0.9 IPA 的 ZxDash 与 EYLink 的关系（2026-11-28）

第三方 500RR 实现（TDSCarKit 1.0.9）的帧格式是 `AA BB CC | LE32 type | u8 flag | LE32 payloadLen | payload`。
与本文 EYLink 的 `AA BB CC | u8 func | 00 00 00 00 | LE32 payloadLen` 对比可知：

- EYLink 的 `func` 恰好等于 ZxDash 的 `LE32 type` 的低字节（type ∈ 0..6），字段位置完全一致；
- `flag` 在参考实现里普通帧恒为 0，与 EYLink 的 4 个零字节中的第 4 字节吻合；
- `payloadLen` 位置相同（bytes 8..11，LE32）。

因此两套实现发出的帧在 type ≤ 255 时**逐字节相同**，同一台仪表可以接受；差异只在应用层时序：

- MIRROR_START/hello 携带手机横竖屏像素（min/max LE16），两个实现一致；
- 参考实现在首个 IDR 前额外发 SPS、PPS 两个 VIDEO_DATA 包和一个 WIDTH_HEIGHT（func 6）；
- 参考实现连上 11113 后发时间同步 JSON `{"data":{"timeZone":"8","timestamp":"<epoch>"},"fun":"time"}`，并每 60 秒重复；
- 参考实现默认仪表地址是 **192.168.21.1**（`EylinkProfile.defaultAddress`）——说明 ZXMOTO 仪表的 AP 网段可能是 192.168.21.x 而不是 EryaNet 默认的 192.168.43.x；本实现因此改为按手机 IP 自动推导网关 `.1`，并允许在设置里手动覆盖；
- 参考实现只走 TCP 11111 + TCP 11113，无 UDP 回退。

如果实车仍连不上，优先核对仪表热点网段与 192.168.21.1 / 192.168.43.1 两个候选地址，其次才是协议层。详见 `docs/zxdash-protocol.md`。


## 附：2026-11-28 实车实测（820R）

车载仪表热点网段为 `192.168.1.x`（SSID `ZX073712`，网关 `192.168.1.1`），端口扫描确认 11111 与 11113 均已在监听（无需 BLE/官方 App 触发）。

日志里仪表 `OK` 包原始字节：

```text
4F 4B 20 03 70 01 20 03 70 01 1E B8 0B
```

按本文件的 13 字节布局解析（全部小端）：

| 字段 | 字节 | 值 |
|---|---|---|
| magic | `4F 4B` | `OK` |
| portraitW | `20 03` | 800 |
| portraitH | `70 01` | 368 |
| landscapeW | `20 03` | 800 |
| landscapeH | `70 01` | 368 |
| fps | `1E` | 30 |
| bitrateKbps | `B8 0B` | 3000 |

⇒ 820R（与 500RR 相同）的镜像窗口是 **800×368 @ 30 FPS、3000 kbps**，而不是原先假设的 800×480。

因此 v5 起：

- `EylinkProfile.zxmoto500rr/.zxmoto820r` 的 CarPlay 画布声明为 **1600×736**（800×368 的 2 倍，比例 2.1739）；
- 编码按 `OK` 的 800×368 做精确 0.5 缩放（`fittedImage`），画面铺满窗口、没有左右黑边；
- `MIRROR_START` 仍发手机原生屏幕尺寸（竖屏 1176×2560 之类的 min/max），不改；
- `WIDTH_HEIGHT`（func 6）每 2 秒发一次，横屏长边在前。

另外 v5 增加了锁屏/后台诊断：每 30 秒写一条 `后台心跳`，崩溃（未捕获异常或 SIGABRT/SIGSEGV 等）写 `CRASH` 行，
配合 iPhone 的三处设置（CarPlay 锁定时允许、自动开启画中画、App 内锁屏与后台继续运行）判断“锁屏 5 分钟后退出”的原因。

诊断日志持久化在 App 的 `Documents/Diagnostics/`（`current.log` + 轮转 `previous.log`，合计约 2 MB，
文件 App › 我的 iPhone › CarWithin › Diagnostics 可直接查看），**App 被系统终止后仍保留**；
启动时先写 `App 启动：…` 和 `上次运行最后一行：…`，App 内「日志 → 载入已保存日志」可查看上次运行记录。

### 附：v7 会话/启动诊断（2026-11-28）

v7 在 v5/v6 诊断之上补充：

- 停止 CarPlay（来源：…）：stop() 开头记录 4 帧调用栈（symbol），用于区分用户点停止、锁屏后会话被系统结束、链路失败等路径；
- CarPlay 会话结束：<message>：sameDevice.onFinished 记录系统/接收端给出的结束原因；若结束时 App 在后台且「锁屏与后台继续运行」开启，回到前台会自动重启 CarPlay；
- 启动阶段：iewDidLoad 完成、iewDidAppear 开始/完成、自动检查更新开始/结束，用于定位启动崩溃发生在哪个阶段（v6 在 iOS 27.0.1 上有两次启动崩溃：NSInvalidArgumentException -[__NSArrayM insertObject:atIndex:]: object cannot be nil，全 UIKit 帧）；
- 崩溃记录：未捕获异常记录**全部**调用栈帧 + 崩溃前 16 KB 日志（CRASH 最近日志），信号崩溃仍走 async-signal-safe 的 open/write/close。

## 附：2026-11-29 v8 内存修复（820R 实车）

V7 日志显示：投屏过程中 `phys_footprint` 从 251 MB 线性涨到 6519 MB（约 70–100 MB/s，90 秒内），
随后 App 被 iOS jetsam 终止（日志中没有 `CRASH` 行，重启后直接出现 `App 启动` + `上次运行最后一行`）。
由此确认「后台无法保留」的根因不是保活失效，而是内存暴涨被杀。

v8 改动：

- `fittedImage` 正常路径改为 `vImageScale_ARGB8888` + `CVPixelBufferPool` 复用目标缓冲（32BGRA + IOSurface，
  minimumBufferCount 3），不再每帧 `CVPixelBufferCreate` + 软件 `CIContext.render`；仅当 CarPlay 画布与 `OK`
  窗口宽高比差 >1% 时才回退 CoreImage 兜底（保持黑边、不变形）；
- 每 5 秒日志 `EYLink 运行统计：内存 N MB，解码 N 帧，编码 N 帧，丢弃 N 帧，编解码器重建 N 次`；
- 每 2 秒自检内存：>1200 MB 且距上次重建 >10 秒时重建解码器/编码器/缓冲池并请求关键帧
  （日志 `EYLink 内存偏高…`、`EYLink 内存重建后：…`）。

## 附：2026-11-29 v9 心跳/发送遥测与手动重置（820R 实车）

V8 实车日志（101,958 B / 1697 行）显示：内存稳定在 34–80 MB、后台连续 195/187 秒存活，
“后台自动停止”已被内存修复解决；但出现两个新现象：

- 仪表心跳从严格 2 秒逐渐变成 6/8/10/…/34 秒不等（手机侧 `POST /feedback`、解码/编码计数始终正常），
  提示卡顿在仪表侧；
- 用户反馈镜像画面卡死后，断开重连也无法恢复 CarPlay 投屏（该时段日志未覆盖，日志在 17:10:39 结束）。

v9 增加：

- 心跳间隔日志：`EYLink 仪表心跳间隔异常：X 秒（正常约 2 秒），仪表侧可能卡顿`（>6 秒且 10 秒限频）；
- 发送统计：`EYLink 运行统计` 行增加发送帧数/字节、写失败次数、仪表心跳次数与最近心跳间隔；
- 心跳看门狗：已连接且 >60 秒没有仪表心跳时自动重建镜像连接（`EYLink 仪表心跳已停止 N 秒，重建镜像连接…`）；
  重建流程先补发 MIRROR_STOP、关闭两条 socket，再由连接循环重新握手；
- 视频写入连续失败 ≥3 次自动重建（`连续 N 次视频写入失败`）；
- 设置页新增「重置 EYLink 连接」按钮，手动触发同一条重建流程，无需重启 App。


## 附：2026-11-30 车把媒体键实验（已回退）

v10 曾尝试把车把/蓝牙媒体键转成 CarPlay 多媒体 HID：仪表蓝牙与 iPhone 配对后，预期车把的
「播放/暂停、上一曲、下一曲」以 AVRCP 系统媒体遥控到达 iPhone，再注册 `MPRemoteCommandCenter`
转发给 `CarPlayInfo.HID.media`。

实车结果（2026-11-30）：按车把媒体键时 App 的诊断日志**没有**出现 `收到媒体遥控：…`，
`MPRemoteCommandCenter` 的回调一次都没有触发。说明：

- 车把媒体键没有以系统媒体遥控（AVRCP）到达 iPhone，可能只在仪表本地 UI 生效；
- 因此“媒体键 → CarPlay 媒体 HID”这条链路在现有固件上不通，v10 已回退，版本回到 v9（1.0.6 / 20）。

以后若仍要控制 CarPlay 媒体/界面，只能走：外接 BLE 遥控（App 侧做 BLE 按键映射）、
或让仪表固件把按键事件转发给手机（EYLink 当前 `Parser.Func` 没有任何输入功能号）。
