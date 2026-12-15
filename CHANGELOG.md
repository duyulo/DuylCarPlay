# DuylCarPlay 版本记录

[返回 README](README.md) · [项目说明](DUYLCARPLAY.md)

只记 DuylCarPlay 自身版本；底座 CarWithin 的上游版本记录已随上游文档删除。细节结论见 [DUYLCARPLAY.md](DUYLCARPLAY.md)。

## 1.7.2（build 62）

- statistic 链 + DATA_SUBSCRIBE（0x18043）应答 65604，每轮握手发一次防放大。
- 文档改为当前项目说明，删除上游无关文档（HTTPS/更新协议/摩托车与 BMS 等）。

## 1.7.1

- 98307/98343 兜底：每轮握手发一次 FG+MODULE，覆盖车机超时重发的恢复路径。
- 心跳起始只记一次日志（逐帧豁免），旧版日志载荷 hex 保留。

## 1.7.0（build 60）

- **内帧头 type 字段修正，握手打通**：第二字段是 type 不是时间戳，应答帧 `type=2`、主动帧 `type=3`（metadata 0、FEATURE_CONFIG 1、AUTHEN_RESULT 2）。此前恒写 0，车机只重复版本帧 98305。
- 三会话层成型：#0 百度 CarLife（type 2/3、MATCH→MD_INFO、单缓冲写）、#1 OpenXPlay、#2 Crelay，#3–#7 百度对照组，#8–#98 旧 91 组，共 99 组自动矩阵。
- 模拟车机握手 382/382 自验证后交付实车。

## 1.6.x（诊断矩阵期）

- 1.6.9：91 组自动矩阵全跑完无命中（入站仅 98305 重复 x161，写出送达），排除分写粒度等假设，转向对照百度官方实现找确证差异。
- 1.6.8：调试模式与自动矩阵默认开，App 内自动续跑，主页矩阵进度条。
- 1.6.7/1.6.8：端点插件实验、蓝牙外设实验致崩溃循环，永久禁用。
- 1.6.4：OpenXPlay 基准前置组（顺序/触发/视频占位/心跳节奏/整会话重建）进矩阵。
- 1.6.0–1.6.3：矩阵框架、模块状态周期、首个 98305 后重开 EA 会话等诊断因素逐项入矩阵。

## 1.5.x 及以前

- 以 CarWithin 为底座立项：iPhone 直连、百度 CarLife 有线输出、思域车机为唯一目标；云构建（GitHub Actions `xcode-27`）未签名 IPA + 侧载；MFi 身份三件套经 secrets 注入。
- MATCH 帧与 Crelay 比对、时序/队列假设排查（后证伪，根因在 type 字段）。
