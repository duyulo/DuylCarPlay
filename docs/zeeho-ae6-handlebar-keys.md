# 极核（ZEEHO）车把按键与仪表按键的固件行为记录（AE6 Pro 实测）

本文整理自两份车机固件反汇编分析资料的**文字转写**，用于说明本仓库按键透传功能所依据的协议事实。

> ## 资料来源与致谢
>
> 下列表格中的按键码、按压类型转换与反汇编地址，来自抖音博主 **「专业拧瓶盖员」** 公开的极核（春风 CFMOTO）车机固件反汇编整理（[原帖](https://v.douyin.com/Jbd2pAEapwI/)）。博主把 `cf_easyconnect`（EasyConnect 客户端）与 `cf_dash`（仪表 UI）两块固件的按键路径完整拆了出来，本 PR 的实现直接建立在这份工作之上。
>
> **本文只做数值与结论的文字转写，不转载原始截图**（截图版权归原作者）。如作者对出处标注方式有异议，请联系修改或删除。
>
> 原始固件模块：`cf_` 前缀＝春风 CFMOTO 固件；`cf_easyconnect` 把按键事件经 PXC 控制通道 `0x10350` 发给手机，`cf_dash` 则是仪表自己的 UI 层。

## 1. 车把按键 → `ECBtnCode`（资料 7.2 节，`cf_easyconnect` 文件偏移 `0x2dd48` 起的 LE uint32 表）

| # | 车把键 | 原厂 `mii::Input::KeyCode` | 固件偏移 | `ECBtnCode` | 枚举 | 原厂投屏行为 |
|---|---|---|---|---|---|---|
| 1 | UP | `KEY_UP (2)` | — | **0x1105** (4357) | `EC_BTN_DPAD_UP`（焦点上移） | 已透传给手机端亿连 App |
| 2 | DOWN | `KEY_DOWN (3)` | — | **0x1106** (4358) | `EC_BTN_DPAD_DOWN`（焦点下移） | 已透传 |
| 3 | LEFT | `KEY_LEFT (4)` | — | **0x1103** (4355) | `EC_BTN_DPAD_LEFT`（焦点左移） | 已透传 |
| 4 | RIGHT | `KEY_RIGHT (5)` | `0x2dd54` | **0x1104** (4356) | `EC_BTN_DPAD_RIGHT`（焦点右移） | 已透传给手机端亿连 App |
| 5 | ENTER（确认/OK） | `KEY_ENTER (6)` | `0x2dd58` | **0x1107** (4359) | `EC_BTN_DPAD_CENTER / CONFIRM`（确认） | 已透传给手机端亿连 App |
| 6 | BACK | `KEY_BACK (7)` | `0x2dd5c` | **0x2012** (8210) | `EC_BTN_BACK`（返回） | ⚠️ `cf_easyconnect` 确实发出 `0x2012`，但**短按**被 `cf_dash` 的 `EasyConnectPage::keyEvent`（`0x68dd1c`）抢先拦截，**直接退出投屏页** |

（表中「固件偏移」只保留资料里明确标出的三行；其余行资料未逐行标注地址。）

## 2. 按压类型 → `ECBtnEventType`（资料 7.3 节，`EasyConnectInputListener::onInputEvent`，`0x4269c8`–`0x426aa8`）

| `KeyPressType` (w20) | 含义 | 反汇编分支地址 | 转换后的 `ECBtnEventType` (w22) | 亿连 SDK 事件语义 |
|---|---|---|---|---|
| `0x00` | `KEY_DOWN`（按下瞬间） | `0x4269cc` `cbz w20` | **1** `EC_BTN_EVENT_DOWN` | 按键按下 |
| `0x40` | `KEY_UP`（抬起瞬间） | `0x426a7c` `cmp w20, #0x40` | **0** `EC_BTN_EVENT_UP` | 按键抬起 |
| `0x10` | `SHORT_CLICK`（短按单击） | `0x4269dc` `sub w0, w20, #0x10` | **2** `EC_BTN_EVENT_CLICK` | 单击确认 |
| `0x11` | `LONG_REPEAT`（长按连发） | `0x4269e0` `b.ls` | **2** `EC_BTN_EVENT_CLICK` | 映射为连续单击 |
| `0x20` | `LONG_PRESS`（长按触发） | `0x4269d0` `cmp w20, #0x20` | **4** `EC_BTN_EVENT_LONG_PRESS` | 长按事件 |
| `0x30` | `DOUBLE_CLICK`（双击） | `0x426a84` `cmp w20, #0x30` | **3** `EC_BTN_EVENT_DOUBLE_CLICK` | 双击事件 |

要点：

- `LONG_REPEAT`（`0x11`）被**归一化成 `CLICK`**，所以按住方向键时手机会收到一串 `CLICK`，固件本身不做「连滚」语义。
- 实机上 `LONG_PRESS`（`0x20`）要按住约 1 秒才出现，密度很低；本实现因此改成「按下后 400 ms 未抬起即自行开始周期滚动」，不依赖该帧。

## 3. BACK 为何直接退出投屏（资料 7.4 节，`cf_dash`）

`cf_dash` 的 `EasyConnectPage::keyEvent(KeyCode w1, KeyPressType w2)`：**VMA `0x68dcdc`，文件偏移 `0x28dcdc`**，其中：

```asm
68dd1c: 7100429f  cmp  w20, #0x10      ; w20 == KeyPressType::SHORT_CLICK?
68dd20: 54000141  b.ne 0x68dd48       ; 不是短按则不处理（return 0）
...                                   ; 短按且 KeyCode == BACK → 退出投屏页面
```

结论：**只有 `SHORT_CLICK` 的 BACK 会被 `cf_dash` 吃掉并退出投屏页**；`DOWN`／`UP`／`LONG_PRESS`／`DOUBLE_CLICK` 的 BACK 不经过这条路径。

但 AE6 Pro 车友进一步确认：**BACK 在整车上就是倒车挡**，所以本实现对该键**完全不映射**（详见 `App/ZeehoInput.swift` 注释），不是「只避开短按」那么宽松。

## 4. 与 `App/ZeehoInput.swift` 的对照

| `ECBtnCode` | 固件语义 | 本实现映射的 CarPlay 动作 |
|---|---|---|
| `0x1105` UP | 焦点上移 | `knobPrevious`（上一项） |
| `0x1106` DOWN | 焦点下移 | `knobNext`（下一项） |
| `0x1103` LEFT | 焦点左移 | `knobPrevious`（兜底，车把通常没有左右键） |
| `0x1104` RIGHT | 焦点右移 | `knobNext`（兜底） |
| `0x1107` ENTER | 确认 | `select`；**长按** → Siri |
| `0x2012` BACK | 返回 | **不映射**（整车倒车挡） |
| `0x1040`/`0x1043`/`0x1044`/`0x1047` | 媒体播放/暂停族 | `playPause` |
| `0x1041` / `0x1042` | 下一曲 / 上一曲 | `next` / `previous` |
| `0x1060`–`0x1063` | 方向盘区按键 | 上一项 / 下一项（兜底） |
| `0x1300` / `0x1301` | 接听 / 挂断 | `hookSwitch` / 挂断 |
| `0x1050` / `0x1051` | 音量 +/− | 不映射（CarPlay HID 无独立音量键） |

## 5. 实测记录（极核 AE6 Pro，2048×968 面板）

| 操作 | 固件发出 | 结果 |
|---|---|---|
| 单按 ▲ | `0x10350 {"code":4357,"type":2}` | CarPlay「上一项」 |
| 单按 ▼ | `0x10350 {"code":4358,"type":2}` | CarPlay「下一项」 |
| 单按确认 | `0x10350 {"code":4359,"type":2}` | CarPlay「选择」 |
| 长按确认 | `0x10350 {"code":4359,"type":4}` | 唤出 Siri |
| 长按 BACK | `0x2012`（短按被 `cf_dash` 拦截） | CarPlay 无任何反应（预期） |

## 6. 尚未确认

- `0x1050`/`0x1051`（音量键）在 AE6 Pro 的 PXC 上是否出现：本次实测未见。
- 车把以外的「并行世界」（`0x1200`–`0x1202`）等按键是否在本车型存在。
- `0x20` 触控帧：AE6 Pro 面板无触控，未触发；解析逻辑保留给有触控屏的档位。
