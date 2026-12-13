# 625X（Yunmo）实验档实车测试反馈

## 环境

- 手机：小米 15，澎湃 OS 4（Android 16）
- 车联组件：小米 CarWith 4.0.23（`com.miui.carlink`）
- 仪表：凯越 625X（Yunmo 8200 / JPEG）
- 版本：Android 1.1.0（`4e2ebf24`），仅本地把 `StreamProfile.kove625x()` 帧率 10 → 20 后编译
- 音频：蓝牙耳机（CarWith 开发者设置里关闭「互联通道」）

## 结论

**可以出画，基本可用。** CarWith 作为本机车联组件启动成功，CarWithin 预览显示 `CarLife 848×480 · 接收 22.2 / 预览 24.1 FPS`，625X 仪表端显示 CarLife 画面。

## 实际可用项

- 「启动本机 CarLife」能拉起 CarWith（CarWith 4.0.23 上没有 `CarlifeAdbActivity`，走 `UCarScreenSettingsActivity` 回退，需手动点「无线 CarLife」）；
- 625X（Yunmo）连接、握手、尺寸校验（640×480）通过；
- 640×480 / JPEG q80 稳定推送，仪表出画正常；
- 手机预览、全屏显示正常。

## 问题与建议

### 1. 上下黑边

CarWith 源画面是 848×480（16:9），625X 镜像窗是 640×480（4:3），`Scale.FIT` 等比缩放后上下各留约 59px 黑边。

建议：在 `runYunmo` 把源画面写入 640×480 画布前做**居中裁剪到 4:3**（左右各裁约 74px，不变形、无黑边），或提供 FIT/FILL/CROP 选项。目前先不处理。

### 2. CarWith 自定义 640×480 后右侧被裁

在 CarWith「显示设置 → 分辨率 → 自定义 640×480」后，画面右侧出框/被裁。CarWith 这个自定义分辨率看起来是按 16:9 布局后再裁切，不是重新排版，属于 CarWith 行为，不是 CarWithin 的 bug；建议文档里提示 625X 用户不要改 CarWith 分辨率。

### 3. 动态测试图文字与实际编码不符

`TestPattern` 固定写 `H.264 | TARGET xx FPS` 和 `P2P / UDP 5012 + RTCP 5013`，但 625X 实际走的是 Yunmo TCP 8200 + JPEG。建议按 profile 的 codec/transport 显示，或至少把 625X 的测试图文字改掉。

### 4. 实验档默认 10fps 偏低

625X 默认 `fps=10`；实测 20fps 稳定（状态 22–24 FPS）。建议把 `kove625x()` 默认调到 20fps。

### 5. CarWith 版本差异

CarWith 4.0.23 没有 `com.miui.carlink.castfwk.usb.CarlifeAdbActivity`，当前回退到设置页可用，但用户需要手动点「无线 CarLife」。建议在日志/UI 里明确提示这一步。

## 参考

- 本地 20fps 补丁：`StreamProfile.kove625x()` → `new StreamProfile(640,480,20,1500000,0,Scale.FIT,Codec.JPEG,80,Transport.YUNMO_TCP)`
- fork 构建：https://github.com/gengetsurin-hub/CarWithin/releases/tag/android-v1.1.0-kove20

## 实拍与截图

> 已打码：地图位置、时间、天气/位置文字、里程/温度。

**625X 仪表已出 CarLife 画面**：上下有黑边

![625X 仪表 CarLife](625X-test-images/instrument-carlife-masked.jpg)

**CarWithin 预览**：CarLife 848×480，接收 22.2 / 预览 24.1 FPS

![CarWithin 预览](625X-test-images/phone-carlife-848x480-masked.jpg)
