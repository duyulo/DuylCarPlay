import Foundation

/// 极核（ZEEHO）仪表把件按键与触摸事件。
///
/// 车机固件（`cf_easyconnect`）把车把按键的 `mii::Input::KeyCode` 映射成 `ECBtnCode`，
/// 再把 `KeyPressType` 转成 `ECBtnEventType`，通过 PXC 控制通道 `0x10350` 发给手机；
/// 辅助通道 `0x20` 则是仪表屏触摸/按键事件。两者都交给投屏输出，由 `NativeReceiver`
/// 转成 CarPlay HID。
///
/// 按键码表与按键类型的对应关系，来自抖音博主「专业拧瓶盖员」
/// （https://v.douyin.com/Jbd2pAEapwI/）公开的极核车机固件反汇编整理；
/// 感谢原作者分享，否则没有这份码表就只能靠逐个试码。
enum ZeehoInputEvent {
    case button(code: Int, type: Int)
    case touch(x: Int, y: Int, slot: Int, down: Bool)
}

/// `ECBtnCode`：极核/易联（EasyConnect）的按键码。
///
/// 数值取自车机固件 `cf_easyconnect` 偏移 `0x2dd8c`（原始写入）/`0x2dee8`（编译器折叠）
/// 的 5 个 LE uint32_t 映射表：`KEY_UP/DOWN/LEFT/RIGHT/ENTER → 0x1105/0x1106/0x1103/0x1104/0x1107`；
/// `KEY_BACK → 0x2012`（`EasyConnectInputListener::onInputEvent` 的 0x1064 分支）。
enum ZeehoButtonCode {
    static let talkie = 0x1010
    static let navigation = 0x1020
    static let voiceAssistant = 0x1030
    static let mediaPlayPause = 0x1040
    static let mediaNext = 0x1041
    static let mediaPrevious = 0x1042
    static let volumeUp = 0x1050
    static let volumeDown = 0x1051
    static let mode = 0x1070
    static let appFront = 0x1080
    static let appBack = 0x1090
    static let dpadLeft = 0x1103
    static let dpadRight = 0x1104
    static let dpadUp = 0x1105
    static let dpadDown = 0x1106
    static let dpadCenter = 0x1107
    static let hookSwitch = 0x1300
    static let home = 0x2010
    static let back = 0x2012

    static func name(_ code: Int) -> String {
        switch code {
        case talkie: return "语音对讲"
        case navigation: return "导航"
        case voiceAssistant: return "语音助手"
        case mediaPlayPause: return "播放/暂停"
        case mediaNext: return "下一曲"
        case mediaPrevious: return "上一曲"
        case volumeUp: return "音量+"
        case volumeDown: return "音量-"
        case mode: return "模式"
        case appFront: return "应用切前台"
        case appBack: return "应用切后台"
        case dpadLeft: return "方向左"
        case dpadRight: return "方向右"
        case dpadUp: return "方向上"
        case dpadDown: return "方向下"
        case dpadCenter: return "方向确认"
        case hookSwitch: return "接听/挂断"
        case home: return "主页"
        case back: return "返回"
        default: return String(format: "0x%04X", code)
        }
    }
}

/// `ECBtnEventType`：车机把 `KeyPressType` 转换后的事件类型。
///
/// 固件转换表（`EasyConnectInputListener::onInputEvent`，0x4269c8–0x426aa8）：
/// `0x00 → 1 DOWN`、`0x40 → 0 UP`、`0x10 → 2 CLICK`、`0x11 → 2 CLICK`（长按连发）、
/// `0x20 → 4 LONG_PRESS`、`0x30 → 3 DOUBLE_CLICK`。
enum ZeehoKeyEventType {
    static let up = 0
    static let down = 1
    static let click = 2
    static let doubleClick = 3
    static let longPress = 4

    static func name(_ type: Int) -> String {
        switch type {
        case up: return "抬起"
        case down: return "按下"
        case click: return "单击"
        case doubleClick: return "双击"
        case longPress: return "长按"
        default: return "type \(type)"
        }
    }

    /// 只有单击与长按产生动作；按下/抬起是同一物理按动的前后沿，双击留给后续功能。
    static func isActionable(_ type: Int) -> Bool {
        type == click || type == longPress
    }
}

/// `0x10350` / `0x20` 的载荷解析。已知两种编码：JSON（`{"code":…,"type":…}`）与
/// 小端二进制（两个 uint16：code、type）。
enum ZeehoInputParsing {
    static func parseButton(_ payload: Data) -> (code: Int, type: Int)? {
        var body = payload
        while body.last == 0 { body.removeLast() }
        guard !body.isEmpty else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            let raw = object["code"] ?? object["btnCode"] ?? object["key"]
            guard let code = intValue(raw), code >= 0 else { return nil }
            let type = object["type"].flatMap(intValue) ?? ZeehoKeyEventType.click
            return (code, type)
        }
        switch payload.count {
        case 2: return (Int(payload.uint16LE(0)), ZeehoKeyEventType.click)
        case 4...: return (Int(payload.uint16LE(0)), Int(payload.uint16LE(2)))
        default: return nil
        }
    }

    /// 触摸载荷：`type(u16) x(u16) y(u16) slot(u16)`，从偏移 0 或 8 开始（部分固件带 8 字节头）。
    static func parseTouch(_ payload: Data) -> (x: Int, y: Int, slot: Int, down: Bool)? {
        guard payload.count >= 8 else { return nil }
        for base in [0, 8] where payload.count >= base + 8 {
            let type = Int(payload.uint16LE(base))
            let x = Int(payload.uint16LE(base + 2))
            let y = Int(payload.uint16LE(base + 4))
            let slot = Int(payload.uint16LE(base + 6))
            guard (0...4).contains(type), x <= 2048, y <= 1024 else { continue }
            return (x, y, slot, type == 1 || type == 2)
        }
        return nil
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let value = any as? Int { return value }
        if let value = any as? NSNumber { return value.intValue }
        if let text = any as? String { return Int(text) ?? Int(text, radix: 16) }
        return nil
    }
}

/// 极核按键 → CarPlay HID。设计取舍：
/// - `BACK`（0x2012）在 AE6 Pro 上是整车**倒车挡**，短按被 `cf_dash` 抢走、长按也不应
///   被 CarPlay 占用，因此完全不映射。
/// - `LEFT/RIGHT` 在 CarPlay 旋钮 HID 里没有对应方向，暂按「返回 / 选择」处理，
///   待实车确认再调。
enum ZeehoButtonMapping {
    /// 按住时由调用方反复发送（`NativeReceiver` 的定时器），而不是跟着车机 3 秒一次的
    /// `LONG_PRESS` 帧走，这样滚动手感才连续。
    static func repeatable(for code: Int) -> CarPlayControl? {
        switch code {
        case ZeehoButtonCode.dpadUp: return .knobPrevious
        case ZeehoButtonCode.dpadDown: return .knobNext
        default: return nil
        }
    }

    static func control(for code: Int, type: Int) -> CarPlayControl? {
        switch type {
        case ZeehoKeyEventType.click:
            switch code {
            case ZeehoButtonCode.dpadUp: return .knobPrevious
            case ZeehoButtonCode.dpadDown: return .knobNext
            case ZeehoButtonCode.dpadLeft: return .back
            case ZeehoButtonCode.dpadRight: return .select
            case ZeehoButtonCode.dpadCenter: return .select
            case ZeehoButtonCode.mediaNext: return .next
            case ZeehoButtonCode.mediaPrevious: return .previous
            case ZeehoButtonCode.mediaPlayPause: return .playPause
            case ZeehoButtonCode.voiceAssistant, ZeehoButtonCode.talkie: return .siri
            case ZeehoButtonCode.navigation, ZeehoButtonCode.mode,
                 ZeehoButtonCode.appFront, ZeehoButtonCode.home: return .home
            case ZeehoButtonCode.appBack: return .back
            case ZeehoButtonCode.hookSwitch: return .hookSwitch
            default: return nil
            }
        case ZeehoKeyEventType.longPress:
            // 实测 AE6 Pro：长按确认键可正常唤出 Siri；BACK 属整车倒挡，不参与映射。
            switch code {
            // AE6 Pro 的 BACK 键是整车「倒车挡」，绝不能映射，否则骑行中会误挂倒挡。
            case ZeehoButtonCode.dpadCenter: return .siri
            default: return nil
            }
        default:
            return nil
        }
    }
}
