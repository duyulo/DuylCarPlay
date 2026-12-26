## 1.11.12（build 139）

- 【猜测】断线保护：18:10 音频路由变化停静音保活播放器后跳过恢复，2.6 秒后事件通道 ioError(54)、导航丢失。有线媒体只转发 PCM 不激活音频会话，静音播放器是后台存活唯一音频活动；CarPlay 活跃期改为只对既有播放器 play()（10 秒节流），绝不触碰共享 AVAudioSession 的 category/active，并记录路由变化原因与输出。未实测，不宣称已修好。
- 【用户定调】通话走蓝牙：电话通知默认关并一次性迁移关闭，不再发 65559/模块1 盖住蓝牙电话弹窗；通知关闭时 alert/telephony 下行 mute 不写车机，音乐/导航/Siri 不受影响。投屏内微信横幅由 iOS/微信决定，可能仍在。
- 【猜测】挂断接回 CarPlay 音道：CallKit idle/车机恢复音乐焦点时 play HID + FOREGROUND + 模块表，2/5 秒复核媒体流未重开再补发（实测挂断后媒体流 31–35 秒才重 SETUP）。
- 【记录】CarPlay 接听单向根因未定：下行 PCM 已写 ch3（5.9MB、峰值 31203）车机不播，该通无 CallKit incoming、车机未收模块1=3，电话焦点未切/蓝牙路由占用/格式三候选；蓝牙路绕过，方向盘按键未动。

## 1.11.11（build 138）

- 修复 speechRecognition 切 telephony 时 ch5 车机麦租约未重置，电话建流时串行关开车机麦，并在方案 B 收尾补发 VR=0 模块表。
- 修复车机恢复音乐焦点后仅清除暂停标志、播放器仍保持暂停的问题，恢复焦点时补发一次播放按键。

# DuylCarPlay 版本记录

## 1.11.10（build 137）· 2026-12-26

- 【实测回归修复】无 CallKit 状态时，`modesChanged` 电话占用或 telephony 流建立触发 1.10.26 兼容兜底：开始发送 `65560 type0` + MODULE_STATUS 单项 `(1,1)`，结束发送 `65557 type3` + `(1,0)`；握手未完成时缓存并补发，多个来源去重。
- 【保持】收到 CallKit 状态后停止兜底，继续使用 OpenXPlay 464 的 `65559/65557/65558` 状态路径；方向盘按键保持 DuylCarPlay 原实现。

## 1.11.9（build 136）· 2026-12-26

- 【猜测】通话检测在等待人工提交时继续转发真实电话下行，仅冻结本组统计，避免测试页面停留导致对方声音消失。
- 【猜测】有线方案 2 的 B 型 ch5 一次关开后仍停流，等待 2 秒自动切换到本次实车已持续收帧的 A 型车机麦控制；电话下行继续保持 ch3，不要求手动跑检测组。
- 【诊断】解析 `modesChanged.appStates` 的 `appStateID=2` 电话资源占用并记录；它只表示电话资源被占用，不推断来电、外呼或回铃，不伪造微信来电铃声。CallKit 状态优先。
- 【保持】方向盘按键继续使用 DuylCarPlay 原有映射；没有套用 OpenXCar 的电话 HID 实现。
- 【限制】本轮日志未覆盖 7 分钟连续连接，也未观察到微信来电的 CallKit 状态或接通前 alert 音频，因此来电界面/铃声仍需以实际设备行为确认。

## 1.11.8（build 135）· 2026-12-26

- 【对标】核对用户提供的 OpenXPlay build 464 的 MyLifePhoneCallState、PhoneCalls 和电话通知发送分支。按未结束通话汇总：来电 → 外呼 → 接通 → 空闲，取首个匹配状态。来电发 65559，外呼发 65557，空闲发 65558，接通不发独立事件；再发 65574 单项模块 1（来电 1、外呼 2、接通 3、空闲 0），均 type 3。旧版以 65560 同时表示来电、外呼、接通的做法不符合该版本。
- 【猜测】有线方案 2 默认开启「通话时通知车机」，收到车机画面请求后才发送最新状态；通知与车机麦独立。按实车反馈保留 Duyl 原有方向盘键码、电话切换和 HID 描述。等待接听时给真实 alert 抢占旧提示的机会，持续的低电平提示不反复关开；实况增加 CallKit 状态和等待期下行统计。若微信未向 iOS 提交通话状态或铃声音频，不凭录音和拨号状态模拟响铃。
- 【猜测】08:50:59 事件关闭时 USB 心跳仍在。补上事件写失败和视频异常关闭的恢复入口，关键帧重试耗尽且画面及反馈同时停滞才追加复核；保护仍有通话数据的连接。参考 build 464 的中断、后台任务、重连线索，在旧投屏已停止的重连空档检查播放器，首个关键帧到达、停止或系统到期即释放临时后台任务。未改 USB 握手或活跃投屏的播放策略。模拟验证覆盖恢复判断，不代表已排除实车约 7 分钟断线。

## 1.11.7（build 134）· 2026-12-26

- 【猜测】有线方案 2 参考 [OpenXPlay Stream 的麦克风请求交接](https://github.com/OpenXPlay/OpenXPlay-Stream/blob/fd4fc810619ea6c1bf620876b661b359c2892588/kotlin/carlife/src/main/kotlin/org/openxplay/stream/carlife/CarlifeSession.kt#L355-L393) 和 CarlifeFraming.kt 的 type 0：首次请求 65572，语音转电话复用已开的麦，释放时 65571；不再为通话强制模块 4 或插入旧 A 组电话双帧。保留本项目延迟关麦、一次停流恢复。12/24–26 四份报告的 A 组共 12 组均收 0 帧，B 每轮有回传但最后一轮中断。切 B 至首次记录回传约 1.55–1.59 秒，自动选麦的 24k 前导语音无帧等待改为 2 秒。不是 iPhone 版逐帧复刻。
- 【猜测】有线方案 2 自动下行改用 ch3（48k 双声道），车机麦仍走 ch5。公开 Stream 通话下行默认 ch5；选 ch3 是本车 12/26 第 2、5 组均听到人声的适配，保留手选 ch5。修正连续静音 PCM 期间反复 END/INIT，真正停包和拆流仍结束。上行能否持续、挂断后恢复待实车确认。
- 【猜测】增加当前或最近通话实况：自动统计上下行电平、车机麦最长间断、补静音，查看不播声音或切换通道。六组对照移至高级入口，退出恢复日常 B 路径。未改连接握手、保活或来电通知。此次日志从首帧到 USB 断开约 3 分 11 秒，未覆盖此前 7 分钟断线。

## 1.11.6（build 133）· 2026-12-26

- 【猜测·首通】09:01:32.297 请求电话流，09:01:40.766 才记录响应准备，期间上一条 24k 语音流在激活手机麦。麦克风所有权和慢速录音操作分锁，增加建流耗时日志；有线方案 2 自动选麦的 24k 语音流收到低电平车麦帧时，前 3 秒不急切手机麦。紧随电话拆流的短探针避免抢麦。手选来源、电话车机麦和开麦帧序不变。微信结束通话的原因待实车验证。
- 【猜测·投屏恢复】08:50:59 事件通道关闭时 USB 心跳仍在，旧版 2 秒后整体重启；09:01:44 视频关闭后未见新反馈。记录关闭原因，先复查视频、反馈和通话活动。确认投屏失效后，有线优先只重连本机投屏，10 秒未收到关键帧才触发整机重启兜底。未调整保活播放策略，初始关闭原因待查。
- 【通话检测】点开始记录 type100、电话拆流时间、车机开麦及上行状态；切流时等 3 秒复查。未满足六组检测条件也可分享含版本、端口类型和人工结果的诊断，保留此前分组报告。

## 1.11.5（build 132）· 2026-12-25

- 【通话检测】增加完整人工场景清单：微信语音/视频、手机号来电与车机外呼的铃声、界面、接听/挂断按键、接通后双向听感，以及挂断恢复、锁屏 10 分钟保活和全程断线情况。
- 【通话检测】人工结果以“正常/异常/未记录”写入同一份分享报告；六组 A/B × ch5/ch3/ch4 继续保留底层收包、编码、静音收尾和人工听感数据。

## 1.11.4（build 131）· 2026-12-24

- 【通话检测】六组 A/B × ch5/ch3/ch4 每组结束后暂停，必须选择人工听感并提交才进入下一组，避免页面自动跳过结果。
- 【通话检测】新增“对方听到我的声音”人工标记；报告同时记录提示音、人声和上行听感，并保留自动下行、车机麦回传、编码及补静音统计。

## 1.11.3（build 130）· 2026-12-24

- 【保活回归】以 1.11.0 为基线恢复锁屏/后台保活和原有 CarLife 通话状态路径。
- 【回滚】移除 1.11.2 的独立电话状态帧与 Phone HID 描述改动，避免未建立电话音频时切换车机电话模块导致会话自动断开。
- 【外呼回铃】电话、提示和 `default` 下行流的首个 PCM 不再被低峰值门控丢弃，仍按 ch5/ch4 的静音超时收尾。

## 1.11.2（build 129）· 2026-12-24

- 【对标】按 OpenXPlay Phone HID 描述修正电话设备：Phone application、Hook Switch/Drop 三项报告，避免车机把接听/挂断报告当成 Keypad 输入。
- 【对标】新增 CallKit 来电状态观察，ringing/dialing/active/ended 独立于音频流同步到有线和无线 CarLife；CarLife 握手完成后补发缓存的来电事件，并记录 `phoneCallState`、`notifiedPhoneCallState`、`sentPhoneCallEvent`、`phoneNoticeReady`。
- 【限制】仅能观察系统向 CallKit 发布的电话；微信未发布 CallKit 状态时，仍需用实车日志确认来电通知和铃声是否到达车机。

[返回 README](README.md) · [项目说明](DUYLCARPLAY.md)

只记 DuylCarPlay 自身版本；底座 CarWithin 的上游版本记录已随上游文档删除。
**改这个项目前先读下面的铁律**，每条都是实车或构建实测踩出来的，细节在对应版本条目里。

> **标注口径（2026-12-23，GPT 最高 gpt-6.3-astra 裁定）**：【对标】=关键改动及其参数/时序均有 OpenXPlay build457/461 IPA strings/规格直接证据；【猜测】=无此直接证据，一律标猜测——含自选数值/时序、推断类比、对照百度/Crelay 确证、自研日志/实车修复、UI/清理/构建。**【猜测】不等于没实证，只表示不是照 OpenXPlay 原版改的。**混合条目任一关键细节无确证整条标【猜测】（如 VR 常驻表有线索但周期自选、duck 有 PCMMusicDuck 线索但比例 0.3 自选、方案2通话帧序无逐帧确证、VR=1 常驻已被裁决恒0废弃）。

## 铁律（踩坑清单）

1. 【对标】**内帧头第二字段是 type，不是时间戳。** 百度 / OpenXPlay / Crelay 三家一致：MATCH 与 AUTHEN_RESULT 写 `2`，主动帧写 `3`，metadata 写 `0`，FEATURE_CONFIG 写 `1`。恒写 0 时车机只会每约 3 秒重复版本帧 98305、永不推进——这是 1.4.x–1.6.9 卡死两天的根源，91 组自动矩阵全跑完都没覆盖到这个字段。不要再改回 0，不要回显车机值。
2. 【猜测】**EA 流带 8 字节外多路头**（`[channel][inner len]` + 内帧），双向都要剥/加；MFiSAP 挑战帧无外头，靠「外头无效 + 缓冲恰 33 字节 + 首字节 1」识别。major=2 是 legacy 无挑战。
3. 【猜测】**iAP2 识别参数 6/7 禁止声明 0x1Dxx 识别类消息**，iOS 会以 0x1D03 拒绝识别、会话直接停（1.4.6 实车）。可用表只有 `[0x4301]/[0x4300]` 及扩展档 `[4301,5000,5200]/[4300,5001,5201,5202]`（5000/5200 是配件→手机的订阅请求，写反会被 0x1D03 拒绝，1.8.7 前一直写反、每轮降档 basic）。识别两档：扩展表 → basic，被拒降档、basic 被拒即失败（1.9.0 已证形态）。1.9.2–1.9.4 仪表盘功能（字段表订阅/参数30四档/文件传输会话）实车致画面不显示，已于 1.9.5 按用户令整套去除，识别退回两档，不要再加回。
4. 【猜测】**EA 会话打开要过配对门**：iAP2 识别通过（0x1D02）后才开 EASession，2 秒兜底。EA 与 iAP2 并行无门是早期不稳定因素。
5. 【猜测】**握手批序和应答链缺一不可**：MATCH→MD_INFO→FOREGROUND 立即发（漏 FG 会卡 100%，1.7.0 实车），MODULE_STATUS +500ms；心跳 131074 收 98305 起每 1 秒主动发、**不得用 authenticated 门控**；98371 DATA_SUBSCRIBE 必须应答 65604；98343/98344/98316/98345 统计链应答 65611+65617+65585，每轮一次防放大；重复 98305 幂等重答全批。少任何一环车机都不发 98311/98313、零视频帧。
6. 【猜测】**端点插件私有调用、蓝牙外设后台实验永久禁用**：两者都致启动闪退/崩溃循环（1.6.7/1.6.8），@try 抓不住。无确证签名证据不得恢复。
7. 【猜测】**EA 拆除必须无条件**：closeEA 若按调度模式条件拆除，旧 EASession 不释放协议，iOS 拒建第二个同协议会话，表现为卡住不动（1.6.6）。拆除后要等释放再重建；EASession 创建失败每 2 秒重试；无配件不建会话。
8. 【猜测】**RunLoop `.common` 只能 schedule、不能 `run(mode:)`**，专用线程用 `.common` 跑等于没驱动，双流永不 open（1.6.8 组合 #16）。正确组合：schedule `.common` + run `.default`。
9. 【猜测】**删模块/删代码后必须全仓孤儿引用扫描再推**：1.8.0 清理删残声明名、1.8.1 残留已删变量引用，连坏两次构建。模拟脚本不编译 Swift，推送前 grep 新日志行引用的变量是否已定义、函数块是否插错类。
10. 【猜测】**每版先自模拟再实车**：模拟车机完整握手全 PASS + IPA 核对（bundle `com.duyl.carplay`、版本号、身份三件套 607/558/97 B）后才交付实测。模拟 PASS 不等于实车 PASS，不许宣称。
11. 【猜测】**版本规则**：每次改动升版本号，小修复升 patch、新功能升 minor；IPA 文件名带版本（如 `DuylCarPlay-1.8.3.ipa`）。可用版本包保留作回退（1.7.2 起），修坏了能退。
12. 【猜测】**MFi 身份三件套只经 GitHub Actions secrets 注入**，绝不进仓库、聊天、日志、记忆。本地树和仓库里出现 `.p7b/.cer/.x963` 即事故。
13. 【猜测】**排查先对照已证实现找确证差异，不要盲扫因素**：自动矩阵 91 组跑两天无命中，转向对照百度官方砸壳 IPA 一天找到 type 根因。矩阵和 type 模式开关已于 1.8.3 删除，不要加回。
14. 【猜测】**Wi-Fi 预设存应用容器，侧载重装会清**：靠种子默认 `DuylCar-DVR`（2.4 GHz，信道 6）兜底，密码不硬编码。启动前 SSID 明确不一致拦截，不可读/超时放行。
15. 【猜测】**只借规格、不抄代码**：底座 CarWithin 为 AGPL-3.0-only，私有自测可以，对外分发/网络服务须提供对应源码。OpenXPlay/Crelay/百度实现只作规格对照。
16. 【猜测】**车机麦靠 65572/65571 开关，不靠 MODULE_STATUS**：三方分析定版（1.10.8）——上行 SETUP 发 ch1 65572 开麦、结束/切组合/停止发 65571 关麦，ch5 才送 PCM；MODULE_STATUS 只是导航模块表 1..6 且 4/5=0，VR/MIC 永不置运行。常驻 VR=1（1.10.6）把仪表钉在语音聆听态、周期重发与 8 变体轮换（1.10.7）均未开通道，已撤。silent 时重发开麦帧+断蓝牙 HFP 提示。
17. 【猜测】构建走 GitHub Actions `xcode-27` 未签名 IPA + 侧载；本地 Mac Xcode 14.2 编不了 iOS 27。仓库推送用部署钥匙 git 直推（`~/.ssh/duylcarplay_deploy`），推前仍需用户批准。

## 1.11.0（build 127）· 2026-12-23

- 【猜测】新增「设置 → 声音 → 一通电话自动检测」。有线方案 2 自动档、48k 单声道微信语音接通后手动启动一次。按屏幕倒计时先听提示音、再听对方、最后报组号。每组 9 秒，A/B 各测 ch5、ch3、ch4。A 沿用方案 2，B 退出原通话控制后单独对照公开 [CarlifeSession.kt](https://github.com/OpenXPlay/OpenXPlay-Stream/blob/fd4fc810619ea6c1bf620876b661b359c2892588/kotlin/carlife/src/main/kotlin/org/openxplay/stream/carlife/CarlifeSession.kt#L355-L380) 和 [CarlifeFraming.kt](https://github.com/OpenXPlay/OpenXPlay-Stream/blob/fd4fc810619ea6c1bf620876b661b359c2892588/kotlin/carlife/src/main/kotlin/org/openxplay/stream/carlife/CarlifeFraming.kt#L22-L32) 的 type 0 开关麦帧，不代表 iOS 版实测。
- 【猜测】只在当前检测临时切换，不覆盖手动通道、不修改握手与后台保活。报告分列提示音、真人下行、麦克风回传、上行编码与补静音，记录手动听感标记，不保存音频。写入成功不等于车机出声；仍需双方确认。

## 1.11.1（build 128）· 2026-12-24

- 【猜测】自动通话检测未收到 telephony 时，显示当前/最近的 speechRecognition 及其与电话下行的区别，避免把车机麦克风回传误判成双向通话。

## 1.10.43（build 126）· 2026-12-23

- 【猜测】方案 2 增加自动分流，依据 OpenXPlay 公开的 [AudioPolicy.kt](https://github.com/OpenXPlay/OpenXPlay-Relay/blob/main/android/app/src/main/java/org/openxplay/direlay/bridge/AudioPolicy.kt) 和 [CarlifeAudio.kt](https://github.com/OpenXPlay/OpenXPlay-Stream/blob/fd4fc810619ea6c1bf620876b661b359c2892588/kotlin/carlife/src/main/kotlin/org/openxplay/stream/carlife/CarlifeAudio.kt)，并非 iOS 版逐帧实证。音乐 ch3；提示、default 等 ch4；通话、语音识别 ch5，非音乐保留原采样率和声道。旧的手动 ch3/ch4 选择保留，实测新路径请选「自动」。
- 【猜测】每条流独立开关。ch4/ch5 从最后有声起静默 0.8/2 秒或拆流发送 END，短语音补足 16 KiB。车机麦只接收 ch5 的 360449。按车机模块 3 处理音乐焦点，恢复焦点、播放键或新媒体流解除暂停限制，不在挂断时强制播放。通话双向、仪表退出和音乐恢复待实车验证；保活未改。

## 1.10.42（build 125）· 2026-12-23

- 「设置 → 声音 → 通话下行测试」新增 ch3（媒体，默认）/ ch4（导航语音）手动选择。仅切换 CarLife 的 telephony/default PCM 目标，下次建立音频流生效；麦克风、通话控制和保活不变。诊断日志记录目标通道与 PCM 峰值，供实车对照。

## 1.10.41（build 124）· 2026-12-23

- 【猜测】有线通话下行恢复使用 ch3，不重复初始化音乐通道；电话流不再吃音乐音量，增加下行 PCM 峰值日志。导航和短提示仍走 ch4。
- 【猜测】通话或语音结束后清理 VR 状态；保留上行重建时的 2 秒复用与恢复窗口，不强制触发媒体播放。
- 【猜测】CarPlay 活跃期不重启静音播放器，避免干扰共享音频和事件通道；实车通话、音乐恢复和锁屏长跑待复测。

## 1.10.40（build 123）· 2026-12-23

- 【猜测】对照 OpenXPlay build464 和 2026-12-22/23 断线日志修复通话与保活：`default`/`telephony` 下行 PCM 统一送 CarLife 导航语音通道，避免通话被当成音乐送入 ch3；无 CarLife 转发回调时不再误判为有线输出，恢复本机音频播放；未设置通话方案的安装默认使用 OpenXPlay 方案2（VR 模块常驻、车机麦 ch5）。
- 【猜测】保活在 CarPlay 活跃期检测到静音播放器停止时重建并播放静音播放器，保持现有 AVAudioSession 类别，不再连续跳过恢复；覆盖日志中锁屏约 7–9 分钟后事件通道关闭的路径。
- 【猜测】改动文件：`App/BackgroundKeepAlive.swift`、`App/CarPlayAudio.swift`、`App/CarPlayMediaSession.swift`、`App/CarLifeOutput.swift`、`App/ReceiverViewController.swift`、版本文件。静态检查通过，GitHub Actions 与实车仍需验证。

## 1.10.39（build 122）· 2026-12-22

- 【猜测】对齐 OpenXPlay build457 逐帧时点+保活细节（GPT 最高可用 gpt-6.3-astra 定版，代码自写只借规格）：方案2 VR 全路径常驻——initialModules 握手表、0x26 activeModulesResend、通话开/关全表均模块4=1、MIC=车机（模块6=0），通话序列 VR常驻全表→65560+(1,1)→65572 串行不加延时不等待 ACK，挂断 VR 不联动关闭；方案1 原样不动，车机麦 only。撤 1.10.37 play-only 保活原地恢复及 60 秒节流变量，活跃期不扰动音频会话，保活靠 PiP（BackgroundRunner/PiP 规格）。无确证：T0→T1→T2 毫秒间隔、activeModulesResend 准确周期，不猜不加新变量。模拟 group 115，旧版本/play 断言同步。
- 【猜测】对标 OpenXPlay 音量规格：方案2 telephony 跟随车机音量 wiredVolume，撤 1.10.37 独立增益 1.2 与 0.85 软膝 tanh 限幅（`App/CarPlayAudio.swift` forwardPCM）；方案1 telephony 增益 1.0 原样，音乐跟随 wiredVolume 不变。模拟 group 116。
- 【猜测】通话+保活逐项对标复查（GPT 最高可用 gpt-6.2-astra，gpt-6.3-astra 超时；只借规格）：通话态/VR 分离、VR 常驻表值、PCMMusicDuck、phoneVolume 跟随、BackgroundRunner/PiP 保活均已对齐；逐帧间隔、activeModulesResend 周期、duck 比例无确证不猜不改。修关麦/开麦日志与旧注释与实际出表不一致（方案2 VR 常驻）。模拟 group 117。
- 【猜测】GPT 质检（gpt-6.2-sol，非最高）通话+保活对标复查，改三处功能不等价：①方案2通话 VR 常驻表不依赖 carMicScheme（scheme0 旧设置原漏发开/关表）；②PCMMusicDuck 按通话状态全程 duck（原 telephony PCM 逐帧刷新 0.3s 窗口，静默>0.3s 音乐恢复、挂断残留 0.3s），挂断立即清除，比例 0.3 无确证保留；③退出 CarPlay 活跃期立即检查恢复静音保活循环，不等 2s watchdog。对齐确认：VR 常驻/通话态分离/挂断保持、phoneVolume 跟随、保活活跃期禁扰动靠 PiP（PiP 未开不保证熄屏，属规格内）。逐帧间隔、activeModulesResend 周期、duck 比例无确证不猜。模拟 group 118。
- 【猜测】GPT 再查未对齐处（gpt-6.3-astra 最高可用裁决，只借规格）：必改四项已改——①方案2独立于旧 duylCallScheme=schemeB（探针清理、65560/65557 双帧不再被跳过，方案1不动）；②PCMMusicDuck 通话建立（telephony 流创建）即持有，不等首个下行 PCM 帧；③telephony duck 只压音乐流（media/空），不压 navigation/speech；④resetDuckForNewSession 清 telephony duck 计数（代际守卫防旧流停止误减）。另修关麦日志未发表时误报已发。保活活跃期 play() 返回语义经核退出活跃立即恢复已覆盖，不改；逐帧间隔/activeModulesResend 周期/duck 比例无确证不改。模拟 group 119。
- 【猜测】改动文件：`App/CarLifeOutput.swift`、`App/BackgroundKeepAlive.swift`、`App/CarPlayAudio.swift`、版本文件。本地树无身份材料，未推，实车待验——方案2语音/视频双向、仪表、下行音量跟随、长跑不断。

## 1.10.38（build 121）· 2026-12-22

- 【猜测】重做（用户否决手机麦兜底、要一比一搬 OpenXPlay 通话）：撤方案2 手机 voiceChat 兜底，两方案通话均车机麦 only。1.10.37 实测视频对方卡顿听不到用户、语音来电对方听不到用户（日志 F5FCBE22 17:47：方案2 VR=0 开麦 ch5 只给 1 帧静音停流）。GPT 最高可用 gpt-6.3-astra 照 OpenXPlay build457 规格定版（代码自写只借规格）：VR 模块常驻运行（initialModules/activeModulesResend，模块4=1、MIC=车机）、通话态与 VR 分离，通话开麦序列 VR常驻全表→65560+(1,1)→65572，通话开/关不切 VR，挂断后 VR 保持常驻；接管探针只发 65571 不发 VR=0。方案1 原样不动。已知风险：VR 常驻曾致仪表聆听态（1.10.6），方案2 待实车验对方听见我/仪表/下行。
- 【猜测】改动文件：`App/CarLifeOutput.swift`、`App/CarPlayAudio.swift`、模拟 group 114。本地树无身份材料，未推（远端 3e386d6 为旧版待覆盖）。

## 1.10.37（build 120）· 2026-12-22

- 【猜测】方案2实车通话已通，声音小+自动断线（日志 600FD6C8）。GPT 最高可用 gpt-6.3-astra 定版小修（方案1不动）：方案2 telephony 独立增益 1.2（+1.6dB）不乘 wiredVolume、0.85 软膝 tanh 限幅；断线证据——静音保活 15:30:29 被停后活跃期禁恢复跳过 220 次、15:37:55 事件通道关闭（App 未挂起，EA 心跳/定时器持续），保活播放器原地 play() 恢复（不 setCategory/setActive 不重建会话，60 秒节流）。已知风险：历史 play-only 后事件通道关闭因果未明，待实车长跑验。
- 【猜测】改动文件：`App/CarPlayAudio.swift`、`App/BackgroundKeepAlive.swift`、版本文件、模拟 group 113。模拟 1282/1282 PASS；质检 gpt-6.2-sol（非最高）阻断 NaN 兜底已修后通过；未推。本地树无身份材料。

## 1.10.36（build 119）· 2026-12-22

- 【猜测】两方案实车都不行（日志 2608FA41 14:42 方案2段：探针清理后仍 VR=true 开麦、仪表语音输入、听不到对方）。根因：1.10.35 方案2清探针后共用 VR 分支因 `!carMicOpen` 又发 VR=1 全表。GPT 最高可用 gpt-6.3-astra 按 OpenXPlay build457 行为规格重做方案2（代码自写只借规格）：通话全程 VR 不置1——接管探针 `65571+VR=0→65560+(1,1)→65572`，无探针/重 SETUP/有界恢复开麦前补 VR=0 全表，通话中 speech 探针不置 VR，模块表入口以 plan2CallActive 兜底强制 VR=0（不依赖 callSchemeA/当前设置）；方案1（1.10.26）原样不动。已知风险：VR=false 时 ch5 供流待实车验（1.10.24 停流为方案1语境），停流也不自动回退 VR=1。
- 【猜测】改动文件：`App/CarLifeOutput.swift`、版本文件、模拟 group 112。模拟 1277/1277 PASS；质检 gpt-6.2-sol（非最高）两轮阻断（scheme B 漏防、通话中改设置漏防）修复后通过；未推，实车待验——方案2听见对方/仪表不进语音输入/对方听见我、方案1不回归。本地树无身份材料。

## 1.10.35（build 118）· 2026-12-22

- 【猜测】设置「声音→麦克风」加「通话方案」开关（duylCallPlan，默认 1，下次通话生效）：1=1.10.26 通话版（当前实现原样）；2=OpenXPlay build457 通话行为规格复刻（代码自写只借规格，GPT 最高可用 gpt-6.3-astra 定版）：通话/VR 状态分离（接管先清 speech 探针 VR 再独立开麦、VR 全表只在状态转换发）、PCMMusicDuck（通话期间音乐 duck）、phoneVolumeApplied（telephony 跟随 wiredVolume 不旁路）。帧序基线 65560+(1,1)→VR=1→65572 / 关 65571→65557+(1,0)→VR=0；GPT 注明 build457 逐帧时点无日志确证，方案2 为规格对齐待实车 A/B。
- 【猜测】改动文件：`App/CarLifeOutput.swift`、`App/CarPlayAudio.swift`、`App/ReceiverViewController.swift`、版本文件、模拟 group 111。模拟 1272/1272 PASS；未推，实车待验——方案1通话不回归、方案2双向/仪表/音量。本地树无身份材料。

## 1.10.34（build 117）· 2026-12-22

- 【猜测】1.10.33 实车语音通话仍听不到对方、仪表一直麦克风输入（日志 815521E1 11:53 段：speech 探针 VR 开麦保麦，telephony 接管探针清理已触发 65571+VR=0，通话序列后下行转发车机仍无声）。通话相关代码整段对齐 1.10.26（实车通话正常、最贴近需要，git 1cd3400）：①telephony 增益 1.2 软膝限幅回 1.0 原样；②撤 telephony 标记链，onPCM/onAudioPCM/appendAudio/audio 回两参；③撤 audio() 的 guard streaming||telephony；④撤 media TEARDOWN 的 resetMusicInit/onMediaTeardown；⑤撤 1.10.33 探针清理。核对：CarPlayMediaSession/NativeReceiver 与 1.10.26 逐字一致，CarPlayAudio 仅注释差异，CarLifeOutput 剩余差异仅低频关键帧，Wired 剩余仅 EA 有限连写；禁 play-only、调试标签等非通话保留。GPT 最高可用 gpt-6.3-astra 核对 diff 无漏项，质检 gpt-6.2-astra（非最高，gpt-6.2-sol 超时后换）通过，孤儿引用零残留、括号平衡。
- 【猜测】改动文件：`App/CarPlayAudio.swift`、`App/CarLifeOutput.swift`、`App/CarPlayMediaSession.swift`、`App/NativeReceiver.swift`、`App/WiredCarLifeOutput.swift`、版本文件、模拟 group 110（旧断言同步）。模拟 1267/1267 PASS；未推，实车待验——语音通话听见对方、仪表退出麦输入、对方听见我、长跑/重插/点击不回归。本地树无身份材料。

## 1.10.33（build 116）· 2026-12-22

- 【猜测】1.10.32 实车语音通话仍听不到对方、仪表一直麦克风输入（日志 4F21CA4C：09:10:21.335 speechRecognition 探针 SETUP，21.356 开麦 65572（通话=false，VR=true），21.838 TEARDOWN 保持开麦 2 秒；22.177 telephony SETUP 接管，22.233 下行转发车机，ch5 上行命中正常）。GPT 最高可用 gpt-6.3-astra 照 OpenXPlay 行为规格定版小修（代码自写）：telephony 接管 speech 探针保麦残留时先收尾探针（65571 + VR=0 全表，仪表退出语音输入），再走原通话序列（65560+(1,1)→VR=1 全表→65572）；VR=0 只作探针关麦收尾、非通话开麦终态（1.10.24 教训），不发 65557、不延时、上行序列不动。触发条件 isCall+callSchemeA+carMicOpen+!callStateActive+!preserveCallState，通话重 SETUP/有界恢复/scheme B 不触发；探针延迟关麦已由 claimCarMicLane 取消。
- 【猜测】改动文件：`App/CarLifeOutput.swift`、版本文件、模拟 group 109。模拟 1261/1261 PASS；质检 gpt-6.2-sol（非最高）首轮阻断重 SETUP 区分，加 callSchemeA 后复检通过、无阻断；未推，实车待验——语音通话听见对方、仪表退出麦输入、对方听见我、长跑不回归。本地树无身份材料。

## 1.10.32（build 115）· 2026-12-22

- 【猜测】1.10.31 实车语音通话仍听不到对方、启动 app 卡顿（日志 648F5722：08:24:10 telephony 下行转发后强制重发 MEDIA_INIT ch3，PCM 持续但对方无声）。以 1.10.26 通话正常为底对照下行 diff，GPT 最高可用 gpt-6.3-astra 照 OpenXPlay build457 行为规格定版小修（代码自写）：①撤 1.10.30 通话强制重发 MEDIA_INIT，回 1.10.26 已证下行（telephony PCM 直接走 ch3，MEDIA_INIT 只未初始化时发一次，guard 只拦 music）；②EA 写泵有限连写（每轮最多 4 项或 2ms，FIFO/短写偏移不变）治启动卡顿。关键帧 10 秒低频不变。
- 【猜测】改动文件：`App/CarLifeOutput.swift`、`App/WiredCarLifeOutput.swift`、版本文件、模拟 group 108。模拟 1257/1257 PASS；质检见交付回报；未推，实车待验——语音通话对方声音、启动 app 不卡、长跑不回归。本地树无身份材料。

## 1.10.31（build 114）· 2026-12-22

- 【猜测】回归审计（用户：照 OpenXPlay 照搬、越改问题越多、只小修复不改之前功能）。以 1.10.26（实车通话正常、最贴近需要）为底逐项对比 1.10.27–1.10.30，GPT 最高可用 gpt-6.3-astra 照 OpenXPlay build457 行为规格定版。
- 【猜测】保留：telephony 增益 1.2 软膝（1.10.27）；活跃期禁 play-only（1.10.28）；低频关键帧恢复首 IDR 补帧/10 秒/停滞兜底（1.10.29，不恢复 1.5 秒周期）；media TEARDOWN 只清 musicInitSent（1.10.29）；telephony 首帧强制 MEDIA_INIT ch3（1.10.30，有条件保留待实车）。
- 【猜测】回退/改小：PiP 30 秒心跳撤（关 PiP 恢复画面、无证据治长跑）；guard streaming 只拦 music PCM、telephony 下行不拦（1.10.29 误杀对方声音嫌疑）；EA 写泵连写 4 项回每轮一写；ch5 ≤1 帧 2 秒恢复回零帧 2 秒/有帧 5 秒。
- 【猜测】改动文件：`App/CarPlayPictureInPicture.swift`、`App/CarLifeOutput.swift`、`App/WiredCarLifeOutput.swift`、`App/CarPlayAudio.swift`、版本文件、模拟 group 107。模拟 1253/1253 PASS；质检见交付回报；未推，实车待验——通话双向、重插亮屏有声、点击不卡、长跑不断。本地树无身份材料。

## 1.10.30（build 113）· 2026-12-22

- 【猜测】1.10.29 实车语音通话听不到对方（日志 7CFA6B9C：08:06:25 speechRecognition 下行重发 MEDIA_INIT ch3，08:06:26 telephony 下行转发但未重发）。GPT 最高可用 gpt-6.3-astra 照 OpenXPlay 通话/VR 分离定版小修：telephony 首帧 PCM 前强制重发 MEDIA_INIT ch3，只动通话下行，路由/增益/上行不变。改 CarPlayAudio/CarPlayMediaSession/NativeReceiver/CarLifeOutput/WiredCarLifeOutput forceInit 接线。模拟与质检见交付回报，实车待验。

## 1.10.29（build 112）· 2026-12-22

- 【猜测】1.10.28 实车黑屏（日志 FE7641AA：07:42:49 首帧关键帧到达、连接成功，视频帧持续写出约 1840 字节/帧，07:43:20 手动停止重连后缓存关键帧补发+请求 1 次 108ms 到达，仍黑屏；全日志仅 1 次关键帧请求，EA 心跳活、USB 未断）。根因：1.10.28 取消 1.5 秒周期 IDR 后，P 帧持续到达使停滞兜底（无帧≥3 秒）永不触发，车机解码器晚就绪/重连清参考帧后无重新同步机会。
- 【猜测】GPT gpt-6.3-astra 超时，gpt-6.2-astra 最高可用定版低频恢复：首个实时 IDR 写出后 2 秒补一次（期间第二个实时 IDR 到达取消，缓存补发不计时），稳态距上个实时 IDR 写出满 10 秒才请求（约 40 次/分降到最多 6 次/分，避免打开新 app 卡顿），所有请求共用 2 秒全局冷却，停滞/首 IDR 缺失≥3 秒走停滞分支 10 秒冷却。保活（PiP 心跳/禁 play-only）与通话路径不动。
- 【猜测】改动文件：`App/CarLifeOutput.swift`、`App/Info.plist`、`TDSCarKit.xcodeproj/project.pbxproj`、`CHANGELOG.md`；模拟 group 104 新增 7 项、95f/102d 版本断言同步。
- 【猜测】结果：模拟 1236/1236 PASS（group 104 新增 7 项）；质检 gpt-6.2-sol（非最高）三轮：停滞不清未到期启动补帧、周期独立冷却、已到期补帧被停滞请求消费防重复，终检通过、无阻断；未推 GitHub，实车待验——冷启动/重连亮屏、打开新 app 不卡、熄屏长跑不断、通话不回归。本地树无身份材料。
- 【猜测】追加（同版，用户令最小改动不改之前功能）：1.10.28 实车画面恢复声音不恢复、拔 USB 重插黑屏关画中画才有画面、点击 app 仍卡（日志 D948FEBA：重插 CarPlay 先于 EA 配件启动，MEDIA_INIT/PCM 在 98313 前发出，车机只回 98386 不回 98311/98313，已发送 0 帧；media TEARDOWN 后未重 init）。GPT gpt-6.3-astra 超时、gpt-6.2-astra 最高可用照 OpenXPlay build457 规格定版最小三修：①音乐 PCM 98313 前禁发（丢包不置 musicInitSent）；②media(102) TEARDOWN 清 musicInitSent，下次 PCM 重发 MEDIA_INIT（不动 duck/通话）；③EA 写泵每轮有限连写 4 项（原每轮一写，HID 排视频后），FIFO 不变。改 `App/CarLifeOutput.swift`、`App/WiredCarLifeOutput.swift`、`App/CarPlayMediaSession.swift`、`App/NativeReceiver.swift`；模拟 group 105 新增 4 项。语音通话一并小修：ch5 仅 1 帧静音后停流、等 5 秒有界恢复才命中（峰值 1437，前 6 秒无声），单帧停流同零帧 2 秒恢复（`App/CarPlayAudio.swift` 一行，96l/99g 断言同步）。结果：模拟 1241/1241 PASS；质检 gpt-6.2-sol（非最高）一轮阻断 teardown 重置顺序，改先停旧流再重置后通过；未推，版本保持 1.10.29/112，实车待验——重插亮屏有声、点击不卡、语音通话前段有声。

## 1.10.28（build 111）· 2026-12-21

- 【猜测】1.10.27 实车仍断线（日志 AB8FEB75：18:02:46 PiP 开、18:03:34 后台，18:10:36 play-only 恢复→18:10:38 事件通道关闭自动重启；重连后 18:16:19 事件通道先关闭、18:16:20 才 play-only，约 5–7 分钟后台；EA 心跳活、USB 未断）。用户令 GPT 照 OpenXPlay 改。GPT gpt-6.3-astra/gpt-6.2-astra 超时，gpt-6.2-sol 最高可用，照 OpenXPlay build457 BackgroundRunner/PiP 规格：PiP 真实视频链路+播放状态、会话期彻底关闭静音保活路径。
- 【猜测】修复：①CarPlay 活跃期 revive 彻底禁 play-only/音频会话扰动（删门控 play 分支，不 player.play/setCategory/setActive），后台凭据靠 PiP；②PiP 播放状态心跳：didStart 后每 30 秒 invalidatePlaybackState，finishStop 停心跳，实时 timeRange/requiresLinearPlayback 不变。通话/音量/铃声路径不动。
- 【猜测】改动文件：`App/BackgroundKeepAlive.swift`、`App/CarPlayPictureInPicture.swift`、`App/Info.plist`、`TDSCarKit.xcodeproj/project.pbxproj`、`CHANGELOG.md`；模拟 group 102 新增 4 项、98/100 断言同步。
- 【猜测】结果：模拟 1226/1226 PASS；GPT 质检 gpt-6.2-sol 多轮（deinit停心跳/play入口统一拦截/stop跳过endMediaSession）终检通过、无阻断；未推 GitHub，实车待验——熄屏长跑不断、无 play-only 日志、通话/音量不回归。已知风险：1.10.24 全禁 play 曾 5–7 分钟断，本版靠 PiP 心跳补凭据，实车为准。
- 【猜测】追加（同版）：打开新 app 卡一下。证据 tick 每 1.5 秒定期 requestKeyframe、日志 685 次关键帧请求，IDR 突发致卡。GPT gpt-6.3-astra（最高可用）定版取消周期强刷，保留车机请求画面/网络积压，异常兜底 streaming 无帧≥3 秒且冷却 10 秒请求一次（覆盖首帧超时）。改 `App/CarLifeOutput.swift`；模拟 group 103 新增 3 项，1229/1229 PASS；质检 gpt-6.2-sol（非最高，用户定）一轮阻断补首帧路径后通过。

## 1.10.27（build 110）· 2026-12-21

- 【猜测】1.10.26 实车通话正常（双向/铃声/挂断），长跑断线未测，通话声音小。用户：能解决就解决、不要影响现在功能。GPT gpt-6.3-astra（最高可用）主修定版最小增益：telephony 下行 1.0→1.2（+1.6dB），0.85 软膝 tanh 限幅防削波/Int16 溢出；Gemini 建议 +6dB 未采（过激、回声风险）。只动 telephony 下行增益，媒体/导航/ducking/上行/通话序列不变。
- 【猜测】调试/诊断合并为「调试模式」一个说法（连接调试/调试信息/导出调试日志）。
- 【猜测】改动文件：`App/CarPlayAudio.swift`、`App/ReceiverViewController.swift`、`App/DebugLogViewerController.swift`、`App/Info.plist`、`TDSCarKit.xcodeproj/project.pbxproj`、`CHANGELOG.md`；模拟 group 101 新增 3 项。
- 【猜测】结果：模拟 1222/1222 PASS；GPT 质检 gpt-6.2-sol 通过、无阻断；未推 GitHub，实车待验——通话音量、铃声不爆、对方无回声、双向不回归。

## 1.10.26（build 109）· 2026-12-21

- 【猜测】1.10.25 实车：语音/视频通话来电外呼双向都通；残留语音外呼无铃声（视频有）、挂断后有时声音不切回走手机扬声器、仪表显示麦克风输入中。日志 2026-12-21 10:12–10:14：通话前后 speechRecognition 探针重开 VR=1+65572，挂断后探针切手机麦组合激活失败 cannotInterruptOthers。GPT gpt-6.2-astra（6.3-astra 超时后最高可用，用户令照 OpenXPlay build457 规格）方案：先堵挂断后探针重开、再恢复本地路由、铃声不改通话序列。
- 【猜测】修复：①telephony 下行免 duck 且增益不吃 wiredVolume（phoneVolume，铃声/通话音量域独立）；②通话关麦后 6 秒内 speech 探针不开车机麦/VR（静音上行），仪表退出麦输入；③通话关麦重置 duck 并释放扬声器 override/空闲会话，声音切回车机。通话序列（65560+单项(1,1)→VR=1→65572）不变。
- 【猜测】改动文件：`App/CarPlayAudio.swift`、`App/Info.plist`、`TDSCarKit.xcodeproj/project.pbxproj`、`CHANGELOG.md`。
- 【猜测】结果：模拟 1219/1219 PASS；GPT 质检 gpt-6.2-sol 复检通过、无阻断（Siri 挂断后 6 秒内车麦静音为已知取舍）；未推 GitHub，实车待验——语音外呼铃声、挂断声音切回、仪表退出、双向通话不回归。

## 1.10.25（build 108）· 2026-12-21

- 【猜测】1.10.24 实车更糟修复（日志 diagnostics 2026-12-21：10 分钟断 2 次 08:47:08/08:54:13 事件通道关闭自动重启，来电外呼我方说话都无声、铃声能听到，离车回来无声）。证据：telephony VR=false 开麦后 ch5 仅 1–18 帧 suspect 停流、有界恢复无效；同段 speech VR=true 命中峰值 1278；日志仍「双帧延后首下行包」——1.10.24 立即开麦默认被 1.10.18 迁移存的 duylCallTiming=1 覆盖、从未生效。GPT gpt-6.2-astra（6.3-astra 两次超时后最高可用，用户令按 OpenXPlay build457 规格修）与 Gemini gemini-3.8-flash 独立方案共识：回 1.10.22 通话序列、VR 逻辑分离不等于车机物理供流分离；Gemini 编造的 AUDIO_FOCUS/HEARTBEAT 帧号与 VR 脉冲未采（无规格确证）。
- 【猜测】修复：①回退 VR=0 分离，通话恢复 1.10.22 序列（65560+单项(1,1)→VR=1 全表→65572），关麦保留收敛（65571+65557/(1,0)+VR=0 全表，仪表退出/音量恢复）；②duylCallTiming 一次性迁移到 0（SETUP 立即开麦真正生效，保留铃声改善）；③保活门控 play-only：仅后台+无 CarPlay 音频流+会话兼容+60 秒节流才 player.play()，不 setCategory/setActive（全跳过致 5–7 分钟事件通道关闭；1.10.23 无门控 play 致 1 秒关闭）；④新会话重置 prompt duck（离车回来媒体不卡 30%）。
- 【猜测】改动文件：`App/CarLifeOutput.swift`、`App/ReceiverViewController.swift`、`App/BackgroundKeepAlive.swift`、`App/CarPlayAudio.swift`、`App/Info.plist`、`TDSCarKit.xcodeproj/project.pbxproj`、`CHANGELOG.md`；模拟 group 100 新增 6 项、旧断言同步。
- 【猜测】结果：模拟 1219/1219 PASS；GPT 质检 gpt-6.2-sol 多轮循环（player 重建/VR 补发/playingStreams 锁/duck 串行/claim 原子/TOCTOU 同锁）终检通过、无阻断；未推 GitHub，实车待验——来电/外呼双向+铃声、挂断音量/仪表、熄屏长跑不断、离车回来有声。

## 1.10.24（build 107）· 2026-12-20

- 【猜测】中间断线+外呼无铃无麦+通话后音小仪表语音输入修复（1.10.23 实测；日志 DuylCarPlay-2026-12-20）。断线证据：18:55:10.950 play-only play=true→18:55:12.235 事件通道关闭，18:59:15.924 play=true→18:59:16.024 关闭，USB/EA 心跳仍活，软件断非 USB（18:44/18:51 USB 物理断开为另两次）。外呼 18:55:58 telephony24k 首下行后开麦 ch5 0 帧、5s 恢复仍无；来电 18:59:20 同序恢复后 ch5 持续命中。GPT gpt-6.2-astra（6.3-astra 中转断连后最高可用）与 Gemini gemini-3.8-flash 独立方案，并对照 OpenXPlay 砸壳 IPA 字符串规格（本地仅 build457，build464 文件不在本机，未抽身份）：MyLifePhoneCallState/PhoneCalls 与 VR 分离、BackgroundRunner/keepAliveGraph、PCMMusicDuck/phoneVolumeApplied。
- 【猜测】修复：①撤回 play-only revive，CarPlay 活跃期保活不碰共享 AVAudioSession（含 player.play），长跑靠 PiP/后台生命周期+事件通道自动重启；②通话态独立于 VR——telephony 只发 65560+MODULE单项(1,1) 与 VR=0 全表，不再置模块4=1（语音保留 B VR 窗口）；关麦无条件收敛 65571+65557/(1,0)+VR=0 全表，callStateActive/callPending 不被 speech 上行覆盖，有界恢复继承 isCall；③telephony SETUP 立即开麦为默认（延后改手动 duylCallTiming=1），ch5 零帧有界恢复提前到 2s（有帧停流仍 5s）。
- 【猜测】改动文件：`App/BackgroundKeepAlive.swift`、`App/CarLifeOutput.swift`、`App/CarPlayAudio.swift`、`App/Info.plist`、`TDSCarKit.xcodeproj/project.pbxproj`、`CHANGELOG.md`；模拟 group 98 改写+99 新增 7 项。
- 【猜测】结果：模拟 1213/1213 PASS；GPT 质检 gpt-6.2-sol（用户令质检不用最新模型）首轮不通过（恢复重发通话态/握手期VR表），加 preserveCallState 与关麦发表门控后复检通过、无阻断；未推 GitHub，实车待验——熄屏长跑不断/无 play-only 日志、外呼铃声+对方听到、来电不回归、挂断后音量恢复仪表退出语音输入。

## 1.10.23（build 106）· 2026-12-19

- 【猜测】熄屏长跑自动断开修复（1.10.22 实测视频通话正常、暂时没问题最接近需要；日志 DuylCarPlay-2026-12-19：15:46:35 TEARDOWN 后保活 revive 被 1.10.22 新规跳过达 50 次、静音播放持续停止，18:02 后台约 13 分钟后 18:15:28 事件通道关闭、自动重启成功重连，18:20:07 USB 物理断开此前链路正常）。GPT gpt-6.3-astra（中转站逐个试最高可用）与 Gemini gemini-3.8-flash 独立方案共识：1.10.22 全跳过 revive 留下熄屏无音频后台凭据缺口，恢复保活只能 play-only（原静音 player 直接 play，不 setCategory/setActive/重建，后者是 1.10.21 冻结触发）；USB 物理断开独立问题（线材/供电/车机复位）不归因保活。分歧：GPT 建议默认关 A/B，定版默认开+节流+判别日志（用户要修复长跑，play 后秒断日志可判）。
- 【猜测】修复：CarPlay 活跃期 revive 改 play-only——原 player 已停且距上次尝试 ≥10 秒才 `player.play()` 一次，日志 `[KEEPALIVE] CarPlay活跃期play-only恢复静音保活…play=/isPlaying=`；player 不存在/节流内仍跳过。事件关闭自动重启、媒体看门狗、通话/语音/触摸/方向盘路径不动。
- 【猜测】改动文件：`App/BackgroundKeepAlive.swift`、`App/Info.plist`、`TDSCarKit.xcodeproj/project.pbxproj`、`CHANGELOG.md`；模拟 group 98 新增 5 项。
- 【猜测】结果：模拟 1207/1207 PASS；GPT 质检 gpt-6.3-astra 两轮：首轮不通过（play 隐式激活会话风险），加 sessionCompatible 门控（playback/playAndRecord+mixWithOthers 才 play-only）后复检通过、无阻断；未推 GitHub，实车待验——熄屏长跑 >30 分钟不断、play-only 日志后无秒断、视频通话不回归。

## 1.10.22（build 105）· 2026-12-18

- 【猜测】车机卡住点击无反应修复（1.10.21 晚段日志 18:02–18:28，用户未测视频通话，18:14/18:22 两次手动停止重连）：两次冻结同构——最后关键帧/feedback 后约 1–2 秒出现「后台保持已恢复」（音频路由变化/静音播放已停止），随即「事件通道已关闭」，视频/feedback/关键帧请求全停，但 EA 心跳与车机触摸 ch6 仍入站（HID 走已死的事件通道，故点按无反应）。GPT gpt-6.2-astra（中转站逐个试最高可用）与 Gemini gemini-3.8-flash 独立方案共识：保活 revive 的 setCategory/setActive/player.play 扰动共享音频会话为首要触发，事件通道关闭无自愈放大冻结。分歧按 GPT：不采 Gemini 停 1.5s 定期关键帧（保留已证时序），语音卡（speech SETUP→命中 0.9–1.1s 三次正常）不改开麦时序，判别靠新日志。
- 【猜测】修复：①CarPlay 活跃期保活 revive 直接跳过（不改 category/不 setActive/不 play，日志 `[KEEPALIVE] CarPlay活跃期跳过…`），会话结束 watchdog 自动恢复；②事件通道关闭回调链 CarPlayMediaSession→NativeReceiver→Receiver，运行且已出画时 2 秒后自动 restartCarPlay（新 verified session，不复用旧计数器）；③媒体看门狗：视频静默 >10 秒且事件通道已死才自动重启（静态画面静默不误重启），延迟回调绑启动代际；自动重启 30 秒去重，判别日志 `[MEDIA-HEALTH]`。
- 【猜测】改动文件：`App/BackgroundKeepAlive.swift`、`App/CarPlayMediaSession.swift`、`App/NativeReceiver.swift`、`App/ReceiverViewController.swift`、`App/Info.plist`、`TDSCarKit.xcodeproj/project.pbxproj`、`CHANGELOG.md`；模拟 group 97 新增 8 项。
- 【猜测】结果：模拟 1202/1202 PASS；GPT 质检 gpt-6.2-astra 两轮：首轮不通过（静态画面误重启/延迟回调无代际/Timer 生命周期/carPlayActive 无同步），修复后复检通过、无阻断；未推 GitHub，实车待验——长跑不卡死、卡住时 2–5 秒自动重连、语音消息卡感、视频通话（仍未测）。

## 1.10.21（build 104）· 2026-12-18

- 【猜测】视频通话无声修复（1.10.20 实测视频无声、语音消息卡一下记下后修；日志 DuylCarPlay-2026-12-18：语音电话 telephony 车机麦持续命中，视频段 speech 手机 voiceChat 组合 cannotInterruptOthers 重试未结束即被 telephony SETUP 取代，旧组合继续激活共享 AVAudioSession/等路由，ch5 仅约 11 帧静音后停流 19 秒不恢复，复用失效通道续静默）。Gemini 分析与本地代码审查一致：跨实例 owner/generation 隔离缺失 + ch5 stall 无自愈；嬴政/商鞅派单因 cwproxy http 凭证拒绝、系统连接器批准超时未落地（待批准）。
- 【猜测】修复：①全局 uplink owner，SETUP 同步 claim，superseded 旧实例只清理自己，禁改会话/游标/车道/session-restore/tapSink，cannotInterrupt 重试与路由等待逐轮查 owner；②车机麦通道 owner 化，close/release 校验 owner，复用须同角色且距最后 ch5 ≤0.5s，否则重发 65572+双帧；③通话 ch5 停流自愈：停流 ≥0.7s 重发 65572（双帧不重发），最多 3 次、间隔 ≥1s，判别日志 `[CALL-TX] ch5 停流自愈`/`[GEN-CHK]`。
- 【猜测】改动文件：`App/CarPlayAudio.swift`、`App/Info.plist`、`TDSCarKit.xcodeproj/project.pbxproj`、`CHANGELOG.md`；模拟脚本 group 96 新增 10 项。
- 【猜测】两方案复核（2026-12-18 用户令 GPT 与谷歌分别给方案、GPT 最高模型质检）：GPT gpt-6.1-sol（astra 组内不可用逐个试后最高可用）与 Gemini gemini-3-flash-preview（3.8-flash 503、Pro 429 后换）独立方案共识根因同上；分歧按 GPT——不采 Gemini 首下行延时 200ms 开麦/双帧拆 50ms（保留已证时序），停流自愈改 GPT 有界恢复（停流 ≥1s suspect、开麦满 5s 单次 65571→250ms→65572、双帧不重发、无循环）。
- 【猜测】GPT 质检循环 11 轮（gpt-6.1-sol）：逐轮修复取消门 throws 传播、统一仲裁锁（ownerLock 递归锁覆盖 session/lane/tap/引擎/停放槽校验+副作用）、lane lease、停放 lease+计数责任交接、superseded 统一清理与 lane 回收、MicAutoTester generation 门等阻断，第 11 轮通过、无阻断。
- 【猜测】结果：模拟 1194/1194 PASS（group 96 扩展）；GPT 质检通过；未推 GitHub，Actions 编译与实车待验视频通话双向声音（先语音消息触发 speech 后立刻视频、再单独直接视频），语音卡后修。

## 1.10.20（build 103）· 2026-12-17

- 【猜测】视频通话无声修复（1.10.19 实测语音/语音电话通、视频电话无声；先经谷歌方案 gemini-3.8-flash，再按 GPT 排序+两席收敛实现，冲突不照抄：双帧顺序冻结 65560 type0+MODULE单项(1,1)、不用编造帧）。
- 【猜测】GPT①取消 1.2s 静音判死：通话命中后无声容忍 1.2s→5s、静音包判失败通话 5s（语音保持 1.2s）。GPT②SETUP 立即静音保活采集（首包同步+20ms定时前导，状态锁存）。GPT③移除 800ms 重发双帧：同会话双帧只发一次，探测无 ch5 只打判别日志保持车机通道，本地兜底 4s 后判。两席：状态锁存/禁用1.2s/角色保复用，modesChanged 通话实体字段判别日志 `[CALL-STATE]`（transferType/priority/constraint 全打）。
- 【猜测】首页删没用使用说明（explanation/connectionHelp 本机置空）；设置说明补齐（连接组 footer、麦克风 footer 改用户话）。
- 【猜测】改动文件：`App/CarPlayAudio.swift`、`App/NativeReceiver.swift`、`App/ReceiverViewController.swift`、`App/Info.plist`、`TDSCarKit.xcodeproj/project.pbxproj`、`CHANGELOG.md`。
- 【猜测】结果：模拟 1181/1181 PASS（group 95 新增 6 项）；GPT 质检 gpt-6-luna（Sol 级余额不足逐个试后最高可用）通过、无阻断；未推 GitHub，实车待验视频通话双向声音。

## 1.10.19（build 102）· 2026-12-17

- 【猜测】GPT 质检（gpt-6-luna，Sol 级中转站余额不足）不通过后改阻断，用户令先经谷歌要方案再实现（gemini-3.8-flash，首次 503 重试成功；与已证冲突处不照抄：通话双帧顺序冻结、静音帧不用 0xF8 构造）。
- 【猜测】阻断①静音前导禁 burst：原 SETUP 同步突发 5 包改首包同步发（防 40ms 拆流，1.10.16 已证）+ 其余 4 包由 20ms 定时器逐包发，共 5 包/100ms；静音载荷由现有 Opus 编码器编码全零 PCM（同 encoder 同参数），seq/ts 由 packetizer 连续递增、真实包继承不重置。改动 `App/CarPlayAudio.swift`（leadPaddingRemaining）。
- 【猜测】阻断②自动连接防抖加严：配件接入 0.5 秒改稳定满 2 秒+前台才启动；2 秒内断开取消重计；后台稳定挂起、回前台再判；手动停止抑制自动启动、物理拔线才解除。改动 `App/ReceiverViewController.swift`（scheduleAutoConnect/evaluateAutoConnect）。
- 【猜测】其余六项与 OpenXPlay 默认保留不变（触摸校正/昼夜/连接诊断/小组件/音量记忆/ducking/无请求丢包、车机麦+通话双帧延后）。
- 【猜测】结果：本地模拟 1175/1175 PASS（group 94 新增 7 项）；未推 GitHub，Actions 编译与实车待验——语音首字、通话双向、插线 2 秒自动启动、手动停止不自启。

## 1.10.18（build 101）· 2026-12-17

- 【猜测】按 OpenXPlay 默认（用户令「给他的设置成默认」；最新版 build464 用户实测语音/视频通话均正常）：一次性迁移 `duylV11018OpenXPlayDefaults` 切语音车机麦（B 谷歌 VR窗口+手机兜底）、通话 A 助理双帧+延后首下行包开麦、强制车机禁手机回退；之后手动值不再覆盖（设置已无手动行，见下）。
- 【猜测】搬 OpenXPlay 三项（谷歌排序 P1–P3，只借规格不抄代码）：①静音前导填充（leadPadding/silencePadding）——上行 SETUP 同步突发 5 包/100ms 静音帧垫抖动缓冲/解码器，防车机通道拉起期前约 200ms 语音被剪；②无请求丢麦包（micBytesDroppedWithoutRequest）——无上行请求或车机通道未开时到达的 ch5 PCM 直接丢弃计数、不缓冲进下一条上行（顺带堵住 combos 未建时喂入的越界风险）；③声音 ducking——提示音/导航播报 PCM 活跃期（每块续 300ms）音乐 PCM 压到 30%，播报结束自动恢复，全流共享 renderQueue 无锁。改动文件：`App/CarPlayAudio.swift`（forwardPCM ducking、startSilenceKeepalive 前导填充、feedCarPCM 无请求丢包）、`App/ReceiverViewController.swift`（默认迁移+设置简化）。
- 【猜测】设置再简化（用户令移除测试按钮）：设置→声音→麦克风只留总开关+状态两行，删语音方案/通话方案/通话时机/语音探测全部手动测试行，底层默认即 OpenXPlay 配置。**不搬**（用户/谷歌定）：方向盘返回键（用户令不用）、仪表导航（1.9.4 曾致画面不显示）、超跑声浪（无 CAN）、停车视频（高危）。
- 【猜测】结果：本地模拟全 PASS（见回报），实车待验——语音连发三条看首字是否被剪、微信通话/视频通话两边声音、导航播报时音乐是否自动压低。
- 【猜测】并入六项小功能（用户令，谷歌方案先行、只借规格；UI 优化设置简洁好看）：①触摸校正——左右/上下偏移 ±5%、缩放 95%–105% 三滑杆+恢复默认，`NativeReceiver.touches` 归一化变换钳位，默认不校正；②昼夜模式——沿用 CarPlay 外观跟随系统/浅/深（键 `carPlayAppearance` 不变），设置行改名「昼夜模式」；③连接诊断——诊断页改名并加 USB/Wi-Fi/CarPlay/自动连接/音量/麦克风状态行（只读，不动仪表通道）；④小组件——新增桌面小组件点按 `duylcarplay://start` 启动，WidgetBundle 与实时活动并存，静态时间线；⑤自动连接——默认开，配件接入防抖 0.5 秒自动启动，手动停止不重连，Wi-Fi 拦截不变；⑥音量记忆——声音页车机音量滑杆 0–100%（默认 100%，键 `duylWiredVolume`），PCM 增益乘 ducking，自动恢复。设置首页重组为连接/显示与声音/个性化与车辆/后台与小组件/支持五组。改动文件：`App/ReceiverViewController.swift`、`App/NativeReceiver.swift`、`App/CarPlayAudio.swift`、`ProjectionWidget/ProjectionWidget.swift`。结果：本地模拟全 PASS（见回报），实车待验——插线自动启动、音量记忆恢复、触摸校正手感、小组件点按启动。

## 1.10.17（build 100）· 2026-12-17

- 【猜测】简化麦克风设置（用户令：选择太多看不懂、没找到语音/通话切换）：设置→声音→麦克风只留总开关、语音方案（车机麦克风推荐=B 谷歌 VR窗口+手机自动兜底 / 手机麦克风）、通话方案（A 助理双帧 / B 谷歌协商）两个显眼选择与状态行；删来源/车机麦方案/自动测试轮换/开始自动测试/上次成功组合及麦克风因素整组 UI（会话模式/输入/mix/保活/采样率/声道/编码），底层默认值与自动兜底保留不变。
- 【猜测】并入谷歌+助理结论（1.10.16 日志 current-6f7b9a45：语音三条通、第一次卡两次；telephony 上行被拆全部组合未命中）。修复：①语音/通话轮换游标与 lastGood 分离（`duylMicLastGoodVoice`/`duylMicLastGoodCall`，旧值一次性迁移）——此前 telephony 继承语音游标落到手机 voiceChat 组合，绕过车机麦与通话双帧；②通话强制车机麦、禁手机回退（微信 VoIP 持录音会话，手机组合真实包 0），默认 A 助理双帧，探测无 ch5 只重发开麦帧保持车机通道；③语音轮换改车机B→手机 voiceChat+内置，删手机 default+内置（微信录音时被拆，卡两次第二卡）。改动文件：`App/CarPlayAudio.swift`（ordered 按 isCall 分流、游标/lastGood 分离、通话重发、判别日志前缀 `[SPEECH-CH5]`/`[CALL-TX]`/`[CALL-RTP]`）、`App/ReceiverViewController.swift`（设置开关）。结果：本地模拟全 PASS（见下），实车待验——通话 A/B 各打一通、语音连发三条看是否还卡。
- 【猜测】分歧手动开关（用户令，有分歧设两个手动测试开关，放在通话方案下）：通话时机二选一——首下行包后开麦（嬴政，默认；对质定谳嬴政正确、商鞅认错，`duylCallTiming` 注册默认 1，下行首包钩子触发双帧+65572）/ SETUP 立即开麦（商鞅，保留手动测试）；语音探测二选一——800ms（1.10.3 已证，默认）/ 1400ms（谷歌：车机管道拉起约 1.0–1.2s，与 800ms 结论冲突，`duylCarProbe`）。简化四行设置保留，两个开关紧随通话方案行。

## 1.10.16（build 99）· 2026-12-16

- 【猜测】麦克风自动选择（用户令）：来源默认自动，轮换 车机B谷歌VR窗口 → 手机default+内置 → 手机voiceChat+内置，lastGood优先，电平命中不变；设置保留自动/车机/手机手动。1.10.15 微信语音通、通话无声：自动来源恒轮换（不再受自动测试开关影响），车机静音1.2秒内切手机兜底，命中后1.2秒无声窗口同样切下一组合。一次性迁移切自动+B。百度会话层恢复 1.7.2 模块表 [1,2,3,4,6,8,9] 全零（现版 1..6 且 2/3=1 致百度握手卡 98371 后无 98313）；OpenXPlay 层与 B 组不动，1.10.15 为可用基线。
- 【猜测】通话 A/B 手动开关（用户令，设置→声音→麦克风「通话方案」，默认 A）：A 助理双帧——telephony 开麦前发 65560 type0 + MODULE_STATUS 单项(1,1)（商鞅 8B 载荷），结束 65557 type3 + 单项(1,0)；B 谷歌协商——不发双帧，日志打 SETUP 响应字段、RTP 时间戳步进（48k=960 核对）、静音载荷。仅 telephony 上行触发，语音不变；自动轮换/百度修复/保活保留。
- 【猜测】通话补修（1.10.15 日志 current-35202836）：speechRecognition Opus24k B组命中峰值4383；telephony Opus48k 开麦后约40ms上行被拆、真实包0。静音保活首包改 SETUP 内同步即发（48k 帧长960核对无误）；TEARDOWN 后车机麦保持开麦2秒，重 SETUP 复用通道不重发65572；telephony 48k 快速拆流不推进轮换游标，游标保持车机组合。

## 1.10.15（build 98）· 2026-12-16

- 【猜测】实测默认（1.10.14 日志）：百度会话层握手失败（98305/98371 后无 98313），自动切 OpenXPlay 层连通；B 谷歌 VR窗口车机麦命中（真实包29、峰值3048），A 双席 type0 车机未通。会话层自动顺序改 OpenXPlay→百度→Crelay（自动选项保留），车机麦方案默认 B；一次性迁移切自动+B，之后手动选择持久。百度层本版不修。

## 1.10.14（build 97）· 2026-12-16

- 【猜测】以 1.10.8（c00ff08，用户实测自动测试未闪退）为底重做：1.10.9 起连接闪退，后续删矩阵/日志串行等改动一律不带。只加两项：车机麦 A 双席 type0 / B 谷歌 VR窗口手动开关（设置→声音→麦克风，默认 A，方案连接创建时快照）；信号捕获 SIGABRT/SIGSEGV/SIGBUS/SIGTRAP，backtrace 同步落盘、重启日志读出。

## 1.10.8（build 91）· 2026-12-16

- 【猜测】车机麦三方定版（商鞅/嬴政/Gemini，用户批准）：上行 SETUP 发 ch1 65572 开麦、组合结束/切换/停止发 65571 关麦（空载荷 type3，载荷形态无确证日志明示）；MODULE_STATUS 模块表 1..6 且 4/5=0，撤常驻 VR、周期重发、8 变体轮换与设置「车机麦触发」行；0x26 查询只回 supported。
- 【猜测】silent（800ms 无 ch5）重发开麦帧+蓝牙 HFP 抢占提示（断开车机蓝牙重试），自动测试车机组 1.5 秒无声同样重发+提示。
- 【猜测】lane 交织折叠：双声道取每帧较响一轨（AEC 参考轨不稀释信号），替代平均下混；variant=采样率×声道，车机组合命中后持久化探测格式，自动档优先用已证格式。
- 【猜测】三组合保留：车机麦、手机 default+内置、手机 voiceChat+内置。

## 1.10.7（build 90）· 2026-12-16

- 【猜测】车机麦通道深挖：对照 OpenXPlay build461 strings 新增模块表变体轮换——变体 5 含模块 0 全表 [0–9]（supportsModuleZero 线索）、变体 6 headswap 七模块 [1,2,3,4,6,8,9]、变体 7 VR 首位顺序+MIC=手机（moduleOrder 线索），与原变体 0–4 共 8 变体自动轮换，常驻+周期重发不变。MD_INFO 字段与百度 packPhoneInfo 对照无确证缺项（token/device 字段号无证据，不编造）。
- 【猜测】麦克风组合精简为三组（用户令）：车机麦、手机麦 default+内置、手机麦 voiceChat+内置；删除回声消除与系统输入两组，自动测试/轮换/设置同步，旧 lastGood 指向已删组合迁移清除。
- 【猜测】手机麦静音保活首包改为 SETUP 即发（原延迟 20ms），防 iPhone 在首包前拆流。
- 【猜测】VR 改回仅上行 SETUP 窗口置运行、结束释放回空闲：1.10.6 常驻 VR=1 把仪表置于语音识别聆听态（图标+「取消」不消失，用户实车照片）；ch5 若只在聆听窗口送数据，探测与 SETUP 对齐。模块表常驻发送与周期重发保留（VR 空闲态）。

## 1.10.6（build 89）· 2026-12-16

- 【猜测】车机麦按 OpenXPlay build461 规格移植（只借规格）：全模块状态从握手起常驻发送（initialModules/all_modules，VR=运行、MIC=车机），不再只在发语音时短暂触发 800ms 后释放；认证后每 3 秒周期重发模块表（activeModulesResend 对齐，节奏为我方选择、OpenXPlay 字符串无数值）；触发变体只改常驻表，变体 4 才恢复 VR 空闲。ch5 任意 id 都按 PCM 消费（原只认列举 id），首 3 帧打 id/len/stamp/帧头判别；车机小 id 0x26 模块状态查询应答常驻模块表。车机麦无声时打 OpenXPlay 同款提示（断开车机蓝牙重试），每会话一次。含 1.10.5 全部修复。

## 1.10.5（build 88）· 2026-12-16

- 【猜测】麦克风深挖（1.10.4 实车：自动测试手机组合峰值 559–30242 全过、路由 MicrophoneBuiltIn；实发微信语音路由 CarAudio、喂回 90 包峰值 3/32768 静音）：输入实际是 CarAudio 自环而非内置麦被静音——微信录音占用时 setPreferredInput 被忽略、停放/预热引擎在 CarAudio 路由下建成。修复：选内置输入同时 setPreferredDataSource（底部麦数据源）并打成功/失败日志，激活前、激活后、激活成功后三处复选；停放引擎路由仍 CarAudio-only 时丢弃、在路由切换后重建采集引擎，不再喂自环静音。
- 【猜测】单条语音内快速轮换：采集启动失败（cannotInterruptOthers 等）不再等下条 SETUP，本条内立即切下一组合（静音保活覆盖间隙，每组合每条最多试一次）；静音包判失败由 3 秒缩到 1.2 秒（真实包≥25 且峰值<256，疑自环立即切）。
- 【猜测】车机麦触发变体轮换补齐：一键自动测试改用共享游标逐次推进变体（此前固定设置值、变体0 连测三次），无 ch5 后日志明示下次变体；实发轮换本已推进（日志见变体2）。
- 【猜测】回声消除档格式 0Hz 修复：开启 voice processing 后等格式 settle（最多 500ms 重读）再判无效，采集与自动测试两处。
- 【猜测】overrideOutputAudioPort 排查：仅扬声器出口/CarAudio 输出避让时使用，与输入选择无关，未动。保留 800ms 车机探测、首次权限、电平命中、状态机、异常记录、仪表去除。

## 1.10.4（build 87）· 2026-12-16

- 【猜测】手机麦自环误判修复（1.10.3 实车回归：预热成功但手机 default+内置被判「CarAudio 自环无效」、全程零喂回；1.10.2 微信语音两条转写完整）：根因是预热在连接时提前激活 playAndRecord 会话，路由随后只剩 CarAudio，停放引擎复用路径又瞬间判自环并丢弃引擎。改为预热只建引擎/装 tap/prepare、不激活会话不启动，SETUP 时才激活会话并启动停放引擎（回到 1.10.2 已证激活时机）；预热到期只丢弃引擎、不动音频会话。
- 【猜测】路由判据修正：路由含 CarAudio 不再直接判无效。内置麦克风在可用输入中时先 setPreferredInput 并等待切换，仍含 CarAudio 也继续采集、以 tap buffer 与峰值电平判别（看门狗轮换兜底）；仅当无内置麦克风可用时才判自环无效。停放复用、新建采集、一键自动测试三处共用同一判据，判别日志打路由与可用输入全量。保留 800ms 车机探测、lastGood 优先、触发变体、首次权限、电平命中。

## 1.10.3（build 86）· 2026-12-16

- 【猜测】首条语音卡顿修复（1.10.2 实车：每轮第一条卡一下）：车机麦探测等待 3 秒→800ms，无 ch5 立即切手机组合；触发保持后台监听，ch5 迟到数据（峰值>0）自动切回车机组合；本会话已确认无 ch5 的触发变体不再重复等待。轮换游标改按组合 id（nil=从首位开始），上次成功组合真正排第一（旧索引游标覆盖 lastGood 排序，每轮重付失败组合）。看门狗间隔 500ms→100ms。
- 【猜测】手机采集预热：CarPlay 连接成功（首帧）后预建采集引擎待命（playAndRecord+mixWithOthers，可被微信打断；权限已授权才预热，失败只打日志不影响连接），停放 180 秒，SETUP 到达复用立即喂真实包。延迟预算：首条 = 车机探测 ≤800ms（已确认变体 0ms）+ 预热复用 ~0ms（旧：3 秒探测 + 300–700ms 采集启动且常被拆流）。
- 【猜测】保留触发变体/首次权限/电平命中/状态机/异常记录/仪表去除；握手/type/触屏/硬键/下行未动。

## 1.10.2（build 85）· 2026-12-16

- 【猜测】车机麦克风触发（OpenXPlay 路线）：百度常量确证 VR 模块（4）状态 0 空闲/1 运行（录音）/2 不支持，MIC 模块（6）状态 0 用车机麦/1 用手机麦/2 不支持/3 车机 AEC 麦左/4 AEC 右（apollo-DuerOS Constants）。我方 MODULE_STATUS 一直报 VR=0 空闲，车机不送 ch5 PCM（1.10.0 实车 3 秒无 ch5）。现车机麦组合开始时发 MODULE_STATUS 触发（VR=1 运行），结束/切组合/停止时发 VR=0 释放；OpenXPlay 有 activeModulesResend（重发活跃模块状态）字符串佐证。设置→声音→麦克风因素新增「车机麦触发」五变体（VR运行+MIC车机/AEC左/全部模块运行/AEC右/不触发旧），自动测试轮换时触发变体跨尝试自动轮换（游标持久化），一键自动测试车机组合同样发触发。电平命中判据不变。
- 【猜测】修复 1.10.1 构建失败：`guard let first = lastError ... else { throw first }` else 分支引用 guard 绑定变量不可见，改写为 if let 提前抛错形态；全仓扫同类模式无其他真命中（3 处为字符串内同名误报）。
- 【猜测】首次启动权限索要（用户令）：首次打开应用依次请求麦克风、定位（Wi-Fi SSID 读取）、本地网络（Bonjour 浏览触发）权限，持久标记只请求一次、不每次启动弹窗；拒绝后设置→关于→「打开系统设置（权限）」跳转开启。

## 1.10.1（build 84）· 2026-12-16

- 【猜测】麦克风会话激活 OSStatus 560557684（cannotInterruptOthers）修复（1.10.0 实车：车机麦 3 秒无 ch5、default+内置零包被拆、voiceChat+内置与 default+系统输入启动失败 560557684、回声消除档 CarAudio 自环判无效，五组合约 1 秒全败、喂回 0 包）：微信录音占用时我方 setCategory/setActive 被拒。激活策略改降级序列——启动先打当前类别/模式/选项、isOtherAudioPlaying、secondaryAudioShouldBeSilencedHint；已是 playAndRecord 不改类别只 setActive 并行激活；目标类别失败且为 cannotInterruptOthers 时依次降级保持现类别激活、加 duckOthers、延迟 300ms 重试至多 3 次，每步日志打明，全程不抛死组合（最终仍失败才判组合失败）。自动测试页同策略，占用时明示「其他应用占用（cannotInterruptOthers），先关微信录音再测」并中止测试。
- 【猜测】组合轮换节奏：启动失败（权限/编码器/采集启动）不再本轮连跳下一组合烧完五组，改为推进游标、静音保活保持、下次 SETUP 再试下一组合；全部试完下轮 SETUP 从头再试，不停死最后一组。3 秒无包的看门狗失败仍即时切下一组合。
- 【猜测】输入路由自环判别给系统切换时间：setPreferredInput 内置麦后路由仍 CarAudio 时等待至多约 1 秒（中途重设 preferredInput、路由变化通知照常打日志），切换成功继续采集，超时才判无效。
- 【猜测】保留电平命中/CarAudio 无效/采集复用/状态机/步进标记/异常记录/仪表去除；握手/type/触屏/硬键/下行未动。

## 1.10.0（build 83）· 2026-12-16

- 【猜测】麦克风自动测试误判命中修复（1.9.9 实车：第三次微信语音发出有声，第四五六次只有进度条没声音）：命中判据只数真实包，default+系统输入组合输入路由=CarAudio（虚拟配件自环）喂 2500 包静音被判命中并记上次成功，之后每次优先静音组合。修复：命中须真实包≥25 且峰值电平≥256/32768（约 -42dBFS），纯静音包 3 秒判失败继续轮换，每组合结束/喂回日志打峰值；输入路由为 CarAudio 且无内置麦克风的组合直接判无效；已记的错误 lastGood（系统输入 id4）一次性迁移清除。
- 【猜测】内置麦克风不出包修复：1.9.9 日志内置组合采集中与上行被拆同毫秒、零真实包——采集启动（会话/引擎）耗时长于 iPhone 拆流，且 tap 首批 buffer 被状态门丢弃（state 在 attempt 返回后才置 capturing）。修复：attempt 前置 capturing；采集引擎跨 TEARDOWN→重 SETUP 保持运行 8 秒、同组合复用（tap 经静态 sink 转发到当前上行实例，真实包立即喂，静音保活无空窗）；tap 首 buffer 延迟/格式/帧长、转换器首输出帧数、每组合 tap buffer/丢弃/转换帧数、会话中断与路由变化通知全打日志判别。
- 【猜测】应用内一键麦克风自动测试（用户追加要求）：设置→声音→麦克风组「开始自动测试」，逐组合各采集约 3 秒并提示对着手机/车机说话，测真实包数+峰值电平+输入路由，逐项显示通过/失败与原因（判据包≥25 且峰值≥256），测完汇总推荐组合并可一键设为上次成功/默认；不依赖微信/CarPlay 上行 SETUP，车机麦组合未连接车机明示跳过，可取消。
- 【猜测】车机麦克风：3 秒无 ch5 数据日志明示「车机未送/未触发 VR」并保留组合；无已证 VR 触发规格，只记录车机命令不编造应答。设置选择/因素/轮换/状态机/步进标记/异常记录保留，仪表保持去除，握手/type/触屏/硬键/下行未动。

## 1.9.9（build 82）· 2026-12-16

- 【猜测】设置新增麦克风选择 + 全因素自动测试（用户令）：设置→声音新增「麦克风」组（总开关、来源 自动/车机麦克风/手机麦克风 默认自动、自动测试轮换默认开、状态、上次成功组合）与「麦克风因素」组（会话模式 default/voiceChat/voiceChat+回声消除、输入 内置/系统默认、混音 mixWithOthers、静音保活、车机麦采样率 自动16k/16/24/48k、声道 自动单/单/双、上行编码 按请求/优先Opus/优先PCM）；主页新增麦克风状态行。
- 【猜测】车机麦克风接入（OpenXPlay 路线）：有线 EA 通道表补 ch5，消费 CarLife ch5 VR/0x24 帧（无已证应答规格，只收不答），假定 s16le 按设置采样率/声道下混重采样到上行率、20ms 编码喂回；帧数/字节/峰值电平日志判别静音；车机组合完全不激活手机录音会话（无微信占用）。
- 【猜测】自动测试轮换：组合顺序 车机麦→手机麦 default+内置（Crelay 形态）→voiceChat+内置→voiceChat+回声消除→default+系统输入，上次成功组合优先；判失败=3 秒无真实包/被 TEARDOWN 无真实包（下次 SETUP 续试下一组合）/采集启动失败/权限拒绝；命中=真实包≥25（0.5 秒）记 duylMicLastGood；全败停最后一组（静音保活开则保持上行）；手动选来源/因素不轮换。状态机/串行队列/步进标记/异常记录/1.9.8 prepare 顺序保留，仪表保持去除。

## 1.9.8（build 81）· 2026-12-16

- 【猜测】麦克风引擎 prepare 崩溃修复（1.9.7 实车点击发送微信语音即断开，异常记录确证：`com.apple.coreaudio.avfaudio: required condition is false: inputNode != nullptr || outputNode != nullptr`，栈在 NativeMicrophone.beginCapture，最后步骤「引擎 prepare（voiceChat普通采集）」）：AVAudioEngine 在 inputNode/outputNode 均未实例化时 prepare() 抛 NSException，Swift 无法 catch。原顺序 prepare 在读 inputNode 格式、installTap 之前。修复：prepare 前先实例化 inputNode/mainMixerNode、读并校验输入格式（采样率/通道数非零）、installTap，最后才 prepare；会话激活后前置检查 isInputAvailable，不可用则该档失败降级/静音保活兜底不崩溃；三档阶梯每档新引擎同序，拆除仍先 stop 再拆 tap。状态机/串行队列/步进标记/异常记录/静音保活/mixWithOthers/内置麦克风保留。**铁律补充：AVAudioEngine.prepare 前必须先触碰 inputNode 或 outputNode 实例化节点。**

## 1.9.7（build 80）· 2026-12-16

- 【猜测】发微信语音应用崩溃修复（1.9.6 实车：画面已恢复，首次语音 SETUP 静音保活正常不再循环拆流，第二次 SETUP 启动采集后日志戛然而止、重启打「上次退出非干净」，屏幕断开）：崩溃点未确证（日志异步落盘、崩溃丢尾段），嫌疑分级——①采集启动全程在主线程同步执行（setCategory/setActive/engine.prepare/start），后台被微信唤起时阻塞或异常；②回声消除档（setVoiceProcessingEnabled）首选；③旧/新麦克风实例无状态机防重入，旧实例会话恢复可能干扰新实例；④静音保活定时器与真实包分处不同队列。修复防崩优先：①NativeMicrophone 显式状态机 idle→starting→capturing→stopped + generation，全部状态变更串行到专用 uplinkQueue，start/stop/权限回调/tap/配置变化/静音保活/真实包同队列，防重入、旧回调按 generation 丢弃；②采集启动移出主线程；③普通采集档优先（voiceChat普通→default普通→voiceChat+回声消除最后）；④每步同步写 UserDefaults 步骤标记 duylMicStep 并打日志，下次启动非干净退出时打出最后步骤；⑤NSSetUncaughtExceptionHandler 同步记录异常名/原因/调用栈前 8 行，下次启动打出；⑥会话恢复仅在无活跃采集时执行；⑦麦克风路径 force unwrap 清除（端口/converter/Opus 缓冲），tap 重装前先移除旧 tap，引擎先停再拆 tap。握手/type/触屏/硬键/音频下行/状态显示未动，仪表保持去除。

## 1.9.6（build 79）· 2026-12-16

- 【猜测】麦克风上行被 iPhone 立即 TEARDOWN 循环 + 微信语音被占用 + 经常断开修复（1.9.5 实车日志：SETUP type100 speechrecognition/telephony Opus 24k 后 0–200ms 即 TEARDOWN streams=[100]、约每 200ms 重新 SETUP、每轮喂回 0 包；微信发语音报「语音被其他应用占用」；进程在循环中途两次消失、无 stop 原因，身份重载后用户手动重启）：根因链——我方 playAndRecord 激活未带 mixWithOthers，打断了请求语音的微信本身，iOS 随即拆上行流并重试；采集输入路由=CarAudio（虚拟配件输入、即我方自己）而非手机麦克风本体；首个真实包永远赶不上拆流。修复：①静音保活——SETUP 即开上行 socket 并每 20ms 喂静音帧（Opus 静音编码帧、真实包 40ms 内让路），采集就绪前上行不空转；②采集与本地播放会话恒带 mixWithOthers，不打断请求语音的应用；③显式 setPreferredInput 内置麦克风并打可用输入/实际路由日志；④上行结束 1.5 秒后会话降回播放（后台保持继续）或 deactivate 通知其他应用，下一轮采集取消降级防类别每 200ms 翻转；⑤循环日志限频（采集中/会话/输入格式/停止行 2 秒一条，喂回包数>0 必打）降每轮开销；⑥SETUP 请求字段全量日志（input/dataPort/controlPort 形态）供判别；⑦干净退出标记 duylCleanExit，启动日志明示上次退出干净/非干净（崩溃/被杀/强退），判别经常断开是进程死还是会话停。SETUP 应答字段核对规格（Redline/DiPlay 已证形态：type/dataPort/controlPort/streamConnectionID，麦克风由请求 dataPort 标示），未改。仪表功能保持去除。

## 1.9.5（build 78）· 2026-12-16

- 【猜测】仪表盘功能整套去除、恢复画面（用户令：1.9.4 实车画面都不显示，「把仪表的去除吧，我再去测试麦克风」，画面回归优先）：去除 0x5000/0x5200 字段表订阅与多时机重发、0x5001/0x5201/0x5202 解析转发、65589/65590/65584 仪表帧与转向码表、专辑图 iAP2 文件传输会话（SYN 三元组恢复原样）与封面重组/压缩、歌词行判定、设置「仪表盘显示」四开关页（duylDash* 旧键一次性迁移清理）；识别退回 1.9.0 已证两档（扩展表 [4301,5000,5200]/[4300,5001,5201,5202] → basic，0x1D03 降档），去除参数 30 组件、四档与扩展表 5002/5203。保留 1.9.1 麦克风格式修复、1.9.4 日志治理（大帧 5 秒汇总）、有线音频、硬键、触屏、状态显示、自动会话层。识别通过后空参数 0x5000/0x5200 声明兴趣与更新仅记录为 1.9.0 已证形态的一部分（媒体端点声明），保留不解析不转发。

## 1.9.4（build 77）· 2026-12-16

- 【猜测】仪表四项全不显示修复（用户实车：四开关全开，歌曲/导航/专辑图/歌词全无；日志尾段零「仪表收到」行、零识别/订阅行）：根因未确证，确证缺陷两处——①0x5200 路线引导订阅 componentID 写 42，而识别从未声明参数 30 组件，引用了不存在的组件；②E1 出站 hex 对视频/音频大帧逐帧刷屏，滚动日志把会话初的识别/订阅行挤出导出尾段，无从判别识别是否降 basic。修复：识别改 Crelay 四档（参数30+扩展表→扩展表→参数30→basic）从最富档起试、0x1D03 逐档降，扩展表补 5002/5203（OpenXPlay 表），参数 30 按 OpenXPlay 形态声明 RouteGuidance 组件 id=1，订阅 componentID 改 1 与之对齐；订阅多时机重发（识别通过/已请求启动 CarPlay/控制连接已验证/首帧已到，各打原因行，OpenXPlay 亦延迟/重复订阅），未声明扩展表档跳过订阅时明示原因与档位；首帧打「仪表摘要」行（档位/订阅/文件传输会话/歌曲导航更新计数），首个 0x5001/0x5201 更新单独打行。日志治理：>512 字节媒体大帧不再打 hex，5 秒汇总帧数/字节；百度单缓冲 write 只打部分写/失败；音频 PCM 帧（196614/262147）不再逐帧打「发 ch」行，小帧 hex 保留。

## 1.9.3（build 76）· 2026-12-16

- 【猜测】专辑图+歌词+仪表盘显示开关（用户要求，参考 OpenXPlay 0.4.0 build461）：专辑图走 iAP2 文件传输会话——链路 SYN 新增会话三元组（2,类型1文件传输,v2），解析手机 SYN 会话表取文件传输会话 id（未协商则日志明示不可用）；NowPlaying 订阅 media 字段表加 26（artwork transfer id），手机切歌后自动推送封面（数据报：字节0 传输 id、字节1 标志+低半字节操作码 Data0/Start1/Cancel2/Setup4/Success5、Last 标志 0x40；v2 Setup 偏移2 八字节大端大小+偏移10 两字节文件类型，2=NowPlayingArtworkData；回复 [id,操作码]），重组上限 2MB/并发 4，迟到或与当前传输 id 不匹配丢弃并打日志，空完成清除旧图。转发 CarlifeMediaInfo albumArt 字段：JPEG 长边 ≤256、≤60KB（192/128 逐档降质），按传输 id 缓存压缩结果防 2 秒标题节奏重压。歌词来源确证：OpenXPlay 二进制无歌词 API/域名，文案「lyrics provided as song titles」——音乐 App 把歌词行作歌名提供、约 2 秒刷新转发；我方标题单变（歌手/专辑/时长不变）判为歌词行立即转发并打「歌词行（标题）收到」日志，2 秒节奏重发保活仪表标题。百度规格无独立歌词帧，不编造。设置新增「仪表盘显示」页四开关（歌曲信息/导航信息/专辑图/歌词，键 duylDashSong/Navi/Artwork/Lyrics，默认全开、持久化、立即生效）：歌曲关发空媒体信息清除、导航关发 action=0 清除（清除帧强制发送不被去重吞）、专辑图关重发无图、歌词关停转歌词行保留歌名；重开立即重发当前状态。

## 1.9.2（build 75）· 2026-12-16

- 【猜测】仪表盘歌曲/导航信息转发（用户上传 OpenXPlay 最新版 0.4.0 build461 参考；旧包 build457，新版新增 cluster 标题节奏/MyLink 歌曲信息等字符串，仪表功能在持续迭代）：iAP2 订阅补字段表（此前 0x5000/0x5200 空参数，iOS 可能不发更新）——NowPlaying 请求 media{1 歌名,4 时长,6 专辑,12 歌手}+playback{0 状态,1 进度,7 来源}，RouteGuidance 带 componentID+更新组。解析 0x5001（增量保留、空串清除）、0x5201（状态/当前路/剩余距离时间/距转向距离/机动列表）、0x5202（机动 index/类型/转向后路名/行驶侧），转发百度规格帧：歌曲 CarlifeMediaInfo 0x10035{source,song,artist,album,albumArt 空,duration,playlistNum,songId,mode 播放1暂停0}+进度 0x10036（秒，变化才发）；导航 CarlifeNaviNextTurnInfo 0x10030{action 引导1结束0,nextTurn 转向码,roadName,totalDistance 距转向米,remainDistance 剩余米,time 剩余秒}。转向码用高德式码表（1左2右3/4稍偏7/8急弯9/10掉头11直行13进环岛24+出口48目的地），百度自有码表未公开，日志并打 Apple 原始类型供实车对照。歌曲身份变化立即发、否则 2 秒限频；导航机动/路名/启停立即发、距离滴答 1 秒限频；无路线/到达发 action=0 清除。专辑图未请求未转发。MODULE_STATUS 导航/音乐已报运行中（1.8.7），MD_INFO 未改。含 1.9.1 麦克风修复一并交付。

## 1.9.1（build 74）· 2026-12-16

- 【猜测】手机麦克风采集启动失败修复（1.9.0 实车：有线出声/方向盘键正常，发语音没声音、不能通话）：日志确证 iPhone 已请求 telephony Opus 48k 上行、权限已授权，首次启动死在格式 guard（「数据格式错误：麦克风格式」，回声消除开启后 inputNode 格式无效或 converter 构造为 nil），之后 iPhone 约每 200ms 重新 SETUP、每次死在 engine.start 的 avfaudio 'fmt?'（2003329396，tap 用查询到的格式安装、回声消除已把实际格式改掉）。修复：tap 改 format:nil 用硬件实际格式；converter 改首帧实际格式懒构造、格式变化自动重建；三档降级阶梯 voiceChat+回声消除→voiceChat 普通采集→default 普通采集，每档新 AVAudioEngine+prepare，档位失败打明日志；AVAudioEngineConfigurationChange 时重装 tap 并重启引擎；失败退避（0.5/1/2 秒封顶，跨流共享）防 iPhone 重试风暴刷日志/CPU，权限日志只打一次。日志补齐：session 实际采样率/输入路由、每档输入格式、converter 源→目标格式、Opus 编码器构造单独报错。Opus 参数本身无误（48k/960 帧），未改。

## 1.9.0（build 73）· 2026-12-16

- 【猜测】手机麦克风上行（用户问：没有麦克风语音发不出去，能用手机麦克风吗）：机制核实——CarPlay 会话麦克风输入靠 /info 声明 audioInputFormats（telephony/speechRecognition/default 已声明），iPhone 在 Siri/通话/语音输入时以 type 100 流 SETUP 请求上行（input/dataPort），应用把 PCM/Opus 经 MicrophonePacketizer 加密 RTP 喂回；基座 NativeMicrophone 采集/转换/Opus 编码/权限全套本就存在。断点两处：①采集只在本地播放分支启动，1.8.9 有线音频提前 return，自动/有线模式下麦克风永不启动；②蓝牙/扬声器路由不声明音频资源，iPhone 根本不请求上行。修复：SETUP 请求到达即启动采集（不等下行包），采集自配 AVAudioSession（playAndRecord+voiceChat+回声消除，失败降级普通采集）；新增「手机麦克风」开关（默认开，设置→声音，含实时状态行），开关开时所有声音出口都声明音频资源（下行仍按所选出口：有线转发/蓝牙扬声器本地播放），关时不采集且蓝牙/扬声器恢复旧行为；defaultToSpeaker 不再因有麦克风误加（防蓝牙路由被抢到扬声器）。日志：上行请求（类型/格式/采样率/开关）、权限、采集启动、喂回包计数（首包+每 250 包）、停止总包数。车机麦克风（CarLife ch5 VR/0x24）仍未接入、仅记录。后台模式 audio 已有，锁屏/后台采集靠系统音频会话维持，实车验证。

## 1.8.9（build 72）· 2026-12-16

- 【猜测】有线 CarLife 音频出声（用户实车：没声音必须选蓝牙；OpenXPlay/Crelay 同样无有线声，参考百度官方）：断点确证为三段全缺——CarLife 模式下 soundOutput 恒 .phone 使 audioEnabled=false，CarPlay 会话不声明音频资源、features 剥音频位，iPhone 自行走蓝牙；iOS 侧 PCM 无转发；CarLife 侧无音频帧。修复：声音出口 MyLife（有线）或自动+CarLife 输出时声明音频资源，CarPlay RTP 解码 PCM 转 s16le 48k 立体声（20ms 分块、线性重采样、单声道复制）转发车机，本机不播放；明确选车机蓝牙/iPhone 扬声器不被覆盖。百度规格：音乐 ch3 MEDIA_INIT 0x30001{48000,2,16}+MEDIA_DATA 0x30006，提示音 ch4 NAV_TTS_INIT 0x40001+NAV_TTS_DATA 0x40003+静默 0.8 秒 NAV_TTS_END 0x40002；AAC_SUPPORT=0 表示走 PCM；积压 >256KB 丢帧防陈旧音频；EA 通道表加 ch4。麦克风上行（ch5 VR/0x24）仅记录未实现，Siri/通话下行暂随音乐通道。音频资源恢复后媒体硬键是否被 iOS 接受，靠日志判别。

## 1.8.8（build 71）· 2026-12-16

- 【猜测】硬键注入无效修复（1.8.7 实车：15/16 到达并映射但 CarPlay 无反应，14 未映射，音量正常）：①键码表纠正为百度自有 KEYCODE_* 表（apollo-DuerOS ServiceTypes.kt），不是 Android 码——14=BACK→返回、15=SEEK_SUB→上一曲、16=SEEK_ADD→下一曲、1/30=HOME、2/3=接听/挂断、6/7=选择下/上、20=OK、21–24=方向、31=MEDIA_START→播放、32=MEDIA_STOP→暂停、33=VR_START→Siri，17/18 音量车机本地处理仅记录；此前按 Android 码映射多处错位。②iAP2 识别扩展档方向写反纠正：参数 6 发送表改 [4301,5000,5200]、参数 7 接收表改 [4300,5001,5201,5202]（此前写反，日志 0x1D03 拒绝字段 0006:50015201/0007:52005000 为证，每轮降档 basic、从未订阅 Now Playing）；识别通过后发送 0x5000/0x5200 订阅，0x5001/0x5201/0x5202 更新仅记录；降档兜底不变。③HID 按键按下/释放间隔 80ms（此前背靠背同批发送，可能被接收端合并吞掉；触摸因人工时序不受影响）。④注入全量日志：控制名、媒体会话有无、HID uuid、报告字节、发送/释放结果。媒体描述符与报告索引编码与 DiPlay/CatPlay 已证实现一致，未改；音频关闭时 iOS 是否忽略媒体键仍待实车判别（日志可证注入已发出）。

## 1.8.7（build 70）· 2026-12-16

- 【猜测】车机硬键/方向盘键修复（参考百度官方 CarLife：425992=CarlifeCarHardKeyCode，ch6，proto field1 keycode，Android 键码语义；OpenXPlay/Crelay 按键同样不能用，不作参考）：补全键码映射 15/16 上下曲、33 语音、126/127 分离播放/暂停、5/6 接听挂断；MODULE_STATUS 全层报 8 模块且导航(2)/音乐(3) 运行中（此前百度层 7 模块全零=音乐空闲，车机可能因此不转发硬键）；统计链 65617 改发真实特性标志（此前空载荷）；硬键到达全量日志（键码→映射→authenticated），实车日志可判别车机是否发键。音量键 24/25 无 CarPlay 对应注入，仅记录。

## 1.8.6（build 69）· 2026-12-16

- 【猜测】USB 物理断开自动停：以 connectedAccessories 里 CarLife 配件消失为准判别物理拔线，运行中自动完整停止（与手动点停止等价），大按钮变回启动；流关闭（看门狗重开/创建重试/自动会话层切换间隙）配件仍在，不误停。Wi-Fi 读不到/不一致不触发自动停。重新插线只刷新 USB 状态行，不自动启动。「USB 已断开」状态横幅改橙色警示，连接成功保持绿色。

## 1.8.5（build 68）· 2026-12-16

- 【猜测】主页状态分开显示 Wi-Fi / USB 两行实时状态：Wi-Fi 显示当前 SSID 与预设一致（绿勾）/不一致/未连接，网络变化与回前台自动刷新；USB 显示已连接配件名/未连接，配件插拔与 EASession 开关实时更新。断开（USB 拔线、EA 流关闭、Wi-Fi 不一致、推流停止、手动停止、自动会话层切换间隙）立即清「连接成功」横幅与文案，改断开提示，不再残留。1.8.4 实车触屏/图标正常；方向盘与声音不好使用户定待定，未动。

## 1.8.4（build 67）· 2026-12-15

- 【猜测】修触屏回归：1.8.0 清理删 videoOutput 时连带删了 `NativeReceiver.start` 里的 `displaySize` 赋值，`touches()` guard 恒失败、触摸全丢（画面正常）。恢复赋值；模拟加触屏链路断言（group 54）。教训：删整块代码后要查「声明+guard 读取、零赋值」的孤儿状态，孤儿引用扫描查不出这种。
- 【猜测】全面审计 1.7.2→1.8.4 误删（属性零赋值、零调用函数、defaults 键、资源/plist/entitlements、构建清单、声音/方向盘链路逐项对照）：另修两处附带误删——灵动岛与实时活动设置入口原挂在 BMS 设置区、随 BMS 删除成孤儿，已挂回「后台与画中画」区；`onCarUIRequested` 回调接线恢复。其余删除均为预期下线（无关模块/矩阵/type/实验开关）。

## 1.8.3（build 66）· 2026-12-15

- 【猜测】会话层新增「自动」选项并设为默认：连不了自动切下一层（百度→OpenXPlay→Crelay，上次成功层优先并记忆），收到 98305 后 12 秒未出画面、或 98305 重复 4 次判定失败；没插线不切换；三层全败停下提示不循环。手动选具体层不自动切换。
- 【猜测】删除诊断自动矩阵（99 组组合表、进度条、保活、自动停启续跑）与 type 模式（7 档开关），代码净删约 1066 行；type 写法固定正确值，旧诊断键一次性清理，会话层因素键改名 `duylLayer*`。三会话层握手批序与删除前逐层核对一致。
- 【猜测】仓库大清理：591→129 个文件，删 462 个旧文件（Vendor、旧 docs、Examples、摩托/BMS 等残留），部署钥匙 git 直推打通，删除不再受推送通道限制。
- 【猜测】模拟 386/386。

## 1.8.2（build 65）· 2026-12-15

- 【猜测】修 1.8.1 残留引用 `keepVehicleNavigation`（清理删参数留空块），全仓同类扫描清零。模拟 430/430，构建成功，包体 4.94MB→2.15MB。

## 1.8.1（build 64）· 2026-12-15

- 【猜测】修 1.8.0 清理删残的三处声明名。构建仍失败：`ReceiverViewController.swift:1865` 残留已删变量引用。教训见铁律 9。

## 1.8.0（build 63）· 2026-12-15

- 【猜测】大简化：删 421 个无关文件（九号、BMS、EasyConn、Cfmoto、摩托全系、CarLink、浏览器接收、AirPlay 输出、更新检查），Swift 46,220→15,348 行；诊断只留会话层/type/自动矩阵；默认可连接（矩阵关、调试关、百度层）；连接成功提示（主页文案+绿色横幅+震动）；文档重写为当前项目说明。
- 【猜测】构建失败：删模块残行语法错。远端旧文件当时因推送通道不支持删除而残留，靠显式 68 文件源码清单保证不进构建；1.8.3 才真删。

## 1.7.2（build 62）· 2026-12-15 ✅ 三会话层实车均显示画面

- 【猜测】应答 98371 DATA_SUBSCRIBE→65604（空载荷 type3）；统计链默认化（98343/98344/98316/98345→65611+65617+65585，每轮一次）；98307 独立兜底；手动选会话层自动关矩阵。
- 【猜测】实车：百度 / OpenXPlay / Crelay 三层都有画面。方向盘键、声音未测，无连接成功提示（1.8.0 补）。

## 1.7.1（build 61）· 2026-12-15

- 【猜测】百度批补 FOREGROUND（MATCH→MD_INFO→FOREGROUND，MODULE +500ms）；心跳解门控；legacy established 前移；98307/98343 兜底重发 FG+MODULE 一次；重复 98305 幂等重答；输出设置加会话层手动三档。
- 【猜测】实车：三层都进 CarLife logo 图，卡在未应答的 98371（1.7.2 修）。

## 1.7.0（build 60）· 2026-12-15 🎯 握手打通

- 【对标】**根因修正：内帧头第二字段是 type**（MATCH=2、主动帧=3），此前恒写 0。来源：对照百度官方 CarLife 砸壳 IPA 反汇编，OpenXPlay/Crelay 复核一致。此前「MATCH 与 Crelay 逐字节相同」结论错误，作废。
- 【猜测】百度会话层移植：type 2/3、MATCH→MD_INFO、单缓冲写；三会话层一包轮换矩阵 99 组。
- 【猜测】实车：命中组合 #0，车机发新命令，但漏 FOREGROUND 卡 100%（1.7.1 修）。

## 1.6.9（build 59）· 2026-12-15

- 【猜测】修 RunLoopCommon 组合无首包（铁律 8）；openCompleted 2 秒看门狗降级；同组无首包重开 2 次跳组；无配件不建 EA；组合索引持久化续跑。
- 【猜测】实车：91 组全跑完无命中，入站仅 98305×161，write 全送达。结论：阻断不在已测因素内，转向对照百度官方实现——这是找到根因的转折点。

## 1.6.8（build 58）· 2026-12-15

- 【猜测】彻底禁用蓝牙外设实验（组合 #10 识别阶段闪退）；调试模式与自动矩阵默认开。实车跑到 #16 卡等首包（RunLoop .common 问题，1.6.9 修）。

## 1.6.7（build 57）· 2026-12-15

- 【猜测】彻底禁用实验 D 端点插件私有调用（签名未确认致 CoreAccessories 崩溃，熔断只跳一次便重新武装）；矩阵 App 内自动停启续跑，不用退出重开；自动矩阵默认开。

## 1.6.6（build 56）· 2026-12-15

- 【猜测】修 EA 拆除条件化致旧会话不释放协议（铁律 7）；实验 D 签名校验+闪退环熔断（仍闪退，1.6.7 彻底禁用）。

## 1.6.5（build 55）· 2026-12-15

- 【猜测】修矩阵续跑卡住：EASession 创建失败每 2 秒重试最多 30 次、无首包看门狗。实车 #3 重启后创建失败重试全败，根源是 1.6.6 的拆除问题。

## 1.6.4（build 54）· 2026-12-14

- 【猜测】矩阵 91 组：OpenXPlay 对标组前置（原序批/识别整表/主 RunLoop 一写/端点插件/触发兜底/视频占位/心跳节奏/整会话重建/双外帧拆分）+ 旧 81 组。模拟 300/300。实车只跑 #0–#3 无命中后卡住（续跑缺陷，1.6.5/1.6.6 修）。
- 【猜测】同期确认：GitHub 无同症状公开 issue、无公开百度 iOS EA 文档；许可核查（铁律 15）。

## 1.6.3（build 53）· 2026-12-14

- 【猜测】矩阵 81 组：前置蓝牙外设后台、模块状态 1 秒周期重发、首包后重开 EA、流 open 后预发。未测即被 1.6.4 取代。

## 1.6.2（build 52）· 2026-12-14

- 【猜测】矩阵 75 组；主页矩阵进度条；防自停（stop 来源日志、矩阵保活拦截非手动 stop、看门狗）——起因 1.5.8 应用自停且触发源未记录。

## 1.6.1（build 51）· 2026-12-14

- 【猜测】全因素一包：蓝牙身份、EA 打开时机、publishConnection 等会话级因素以「开关+前置实验组+重启续跑」入矩阵，共 61 组。

## 1.6.0（build 50）· 2026-12-14

- 【猜测】矩阵前置长静默 15 秒、事件分写，共 53 组。未交付被 1.6.1 取代。

## 1.5.9（build 49）· 2026-12-14

- 【猜测】矩阵重排 51 组，分写/帧组合前置 #0–14（1.5.8 实车只跑到 #31，后段从未测到）。

## 1.5.8（build 48）· 2026-12-14

- 【猜测】分写诊断开关；streamReady 回填（此前等推流组合零发送未测，是我方 bug）；矩阵 51 组。实车只到 #31 且应用自停，后段未测。

## 1.5.7（build 47）· 2026-12-14

- 【猜测】Wi-Fi 频段修正：默认种子信道 36→6（2.4 GHz），编辑页加频段选择。实车矩阵 #0–#31 无命中，write 141 次全送达，排除写投递失败。

## 1.5.6（build 46）· 2026-12-14

- 【猜测】Wi-Fi 预设种子兜底（铁律 14）；启动前 SSID 不一致拦截+不一致弹窗（参考 OpenXPlay）。

## 1.5.5（build 45）· 2026-12-14

- 【猜测】帧诊断开关（裸内帧/外头长度含自身/内头 12B）+ 时序诊断（等推流答 MATCH/节奏发送/幂等重答），矩阵 36 组。

## 1.5.4（build 44）· 2026-12-14

- 【猜测】自动矩阵诞生：首个 98305 发组合 #0，车机每次重复推进下一组合，26 组约 80 秒；新命令即记录命中停轮换。

## 1.5.3（build 43）· 2026-12-14

- 【猜测】出入站全帧 hex 日志、每次 write 返回值记录；MATCH 单帧诊断开关。未单独交付。

## 1.5.2（build 42）· 2026-12-14

- 【猜测】诊断开关一包测全部：stamp 回显、MD_INFO 补字段、整包顺序、MATCH 双字段。实车仍重复 98305；单字段 MATCH 未隔离测到。

## 1.5.1（build 41）· 2026-12-14

- 【猜测】MATCH 单字段 `08 01`。未单独实测被 1.5.2 取代。事后证明字段数不是问题，type 才是。

## 1.5.0（build 40）· 2026-12-14

- 【猜测】时序整包：首个 98305 后立即 65538+FOREGROUND+SCREEN_ON+MD_INFO，+500ms MODULE_STATUS，不等 98307；车机协议三档设置；日志改名 DuylCarPlay-日期。实车仍重复 98305——时序非唯一原因（根因是 type）。

## 1.4.9（build 39）· 2026-12-14

- 【猜测】Wi-Fi 预设与实际 SSID 校验（参考 OpenXPlay），当时只警告不拦截。实车：tier 降档、配对开会话正常，车机重复 98305，0 帧。

## 1.4.8（build 38）· 2026-12-14

- 【对标】IdentificationExtension 两档+0x1D03 自动降档；配对门（铁律 4）。来源：对照 Crelay/OpenXPlay 砸壳 IPA。

## 1.4.7（build 37）· 2026-12-14

- 【猜测】识别参数 6/7 回滚 `[0x4301]/[0x4300]`（铁律 3）；模拟加 iAP2 识别校验组。

## 1.4.6（build 36）· 2026-12-14

- 【猜测】修 closeEA 不 bump generation 致新旧流线程抢流；出站队列 8MB 上限丢最旧整帧。实车识别阶段被 iOS 0x1D03 拒绝（1.4.5 的参数表问题）。

## 1.4.5（build 35）· 2026-12-14

- 【猜测】识别参数 6/7 改真实消息表（后证伪，见 1.4.6）；端点显式 publishConnection；98305 幂等；握手前关键帧缓存。模拟 23/23 但未覆盖 iAP2 识别校验——模拟盲区教训。

## 1.4.4（build 34）· 2026-12-14

- 【猜测】未知命令记录 id/hex；协议/流失败 2 秒自动重开 EA（最多 5 次）；pendingBytes 返回真实队列。

## 1.4.3（build 33）· 2026-12-14

- 【猜测】**EA 外多路头修正**（铁律 2）：此前假设无外头，首包误解析。MFiSAP 识别规则、major=2 legacy、版本应答后 2 秒主动发 65540、逐帧日志。

## 1.4.2（build 32）· 2026-12-14

- 【猜测】用户图标内置。实车：EA 配件 Honda China Display Audio 3 已连、EASession 已开，发送 0 帧，车机 100% 后失败；iOS「正在连接…」遮罩挡屏（至今未单独确认是否消失，勿乱改识别身份去猜）。

## 1.4.1（build 31）· 2026-12-14

- 【猜测】**有线 EA 通道从零新建** `WiredCarLifeOutput.swift`：ExternalAccessory 监听 `com.baidu.CarLifeVehicleProtocol`、EASession 双流专用 RunLoop 线程、MFiSAP 被动应答、CarLife 协议经传输抽象复用；有线输出置首并强制默认。起因：1.4.0 实车发现 CarWithin 底座根本没有有线 EA 通道。

## 1.4.0（build 30）· 2026-12-13

- 【猜测】快捷指令/App Intents、URL scheme `duylcarplay://start|stop`、个性化（壁纸/五风格预设/状态栏风格；车机状态栏由 iOS 绘制，应用改不了）。首次实车失败：车机 60% 后「请重新连接」，无 TCP 回调——底座无有线通道（1.4.1 修）。

## 1.3.0（build 29）· 2026-12-13

- 【猜测】音频主路由（自动/车机蓝牙/iPhone 扬声器/MyLife 有线；有线 PCM 当时未真实现，应用内标注待接入）、方向盘键检测页。音频默认定版：蓝牙优先，CarLife PCM 三路为实验。

## 1.2.1（build 28）· 2026-12-13

- 【猜测】推送后未交付即被 1.3.0 取代。

## 1.2.0（build 27）· 2026-12-13

- 【猜测】立项：CarWithin 源码为底座（用户批准），私有仓库 duyulo/DuylCarPlay，bundle `com.duyl.carplay`；MFi 身份三件套经 GitHub Actions secrets 云构建注入，IdentityImport 回退；帧率滑杆 30–60；默认输出 CarLife。手机端可用，未实车。
- 【猜测】目标车型唯一：2023 款混动思域（11 代 e:HEV）Alpine 车机 01.000.330，仅有线百度 CarLife，数据口左前 USB。已证流程：手机连行车记录仪 Wi-Fi 开无线 CarPlay 会话 + USB 直连车机传数据，车机不连 Wi-Fi。

规则（2026-12-23用户定）：不要自己瞎猜，除方向盘按键全部对标OpenXPlay功能，先看他怎么做，让GPT去做去查。
