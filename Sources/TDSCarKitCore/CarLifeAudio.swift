// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// 每次 SETUP 独立标识。相同类型甚至相同 connectionID 的重建也不是同一条流。
struct CarLifeAudioStream {
    enum Role: String { case media, alert, voice, telephony, other }
    enum Lane: Int, CaseIterable { case music = 3, prompt = 4, voice = 5 }

    let id = UUID()
    let type: Int
    let role: Role
    let lane: Lane
    let rate: Int
    let channels: Int
    let uplink: CallUplinkMeter?
    let automaticWiredCall: Bool

    init(type: Int, audioType: String, rate: Int, channels: Int, plan: Int, overrideChannel: Int,
         uplink: CallUplinkMeter? = nil, wired: Bool = false) {
        self.type = type
        self.uplink = uplink
        // OpenXPlay Relay AudioPolicy：default 不是第二路 telephony。
        switch audioType {
        case "media": role = .media
        case "alert", "navigation", "prompt": role = .alert
        case "speechrecognition": role = .voice
        case "telephony": role = .telephony
        default: role = audioType.isEmpty && type == 102 ? .media : .other
        }
        let manual = (role == .telephony || audioType == "default") && [3, 4].contains(overrideChannel)
        // 本车实测 A/B 两种控制下 ch3 均听到人声。只改变有线方案 2 自动通话；
        // ch5 的 360449 仍单独用于车机麦，语音消息和 default 不跟随此项。
        automaticWiredCall = wired && plan == 2 && role == .telephony && overrideChannel == 0
        if automaticWiredCall {
            lane = .music
        } else if manual {
            lane = overrideChannel == 4 ? .prompt : .music
        } else if role == .telephony && overrideChannel == 5 {
            lane = .voice
        } else if plan == 1 {
            lane = role == .alert ? .prompt : .music
        } else {
            switch role {
            case .media: lane = .music
            case .alert, .other: lane = .prompt
            case .voice, .telephony: lane = .voice
            }
        }
        let stereo48k = role == .media || manual || automaticWiredCall || (plan == 1 && lane != .voice)
        self.rate = stereo48k ? 48_000 : rate
        self.channels = stereo48k ? 2 : channels
    }

    /// 有线自动选麦时，给短暂的语音识别流留出切入电话的时间，不提前激活手机录音。
    func speechGrace(wired: Bool, plan: Int, source: Int) -> TimeInterval {
        wired && plan == 2 && source == 0 && type == 100 && role == .voice && rate == 24_000 ? 3 : 0
    }
}

enum CarLifeAudioEvent {
    case started(CarLifeAudioStream)
    case pcm(CarLifeAudioStream, Data, peak: Int)
    case ended(CarLifeAudioStream)
}

/// 仅属于本次 telephony SETUP。麦克风队列计数，车机队列按组读取，不留录音。
final class CallUplinkMeter {
    struct Counts {
        var packets = 0
        var audible = 0
        var peak = 0
        var padding = 0
    }
    private let lock = NSLock()
    private var counts: Counts?
    private var lifetime = Counts()
    var totals: Counts {
        lock.lock(); defer { lock.unlock() }
        return lifetime
    }
    private var alternateMic = false
    // B 组已关闭原车机麦，若提前挂断，下一次 SETUP 不可复用旧的两秒开麦租约。
    var needsFreshOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        return alternateMic
    }
    var testing: Bool {
        lock.lock(); defer { lock.unlock() }
        return counts != nil
    }
    func snapshot(reset: Bool = false, stop: Bool = false, alternateMic: Bool = false) -> Counts {
        lock.lock(); defer { lock.unlock() }
        let result = counts ?? Counts()
        if reset || stop { self.alternateMic = alternateMic }
        if stop { counts = nil }
        else if reset { counts = Counts() }
        return result
    }
    /// 采集包为编码前的大端 PCM；保活包单列，避免把填静音算成麦克风有效。
    func record(_ pcm: Data?) {
        lock.lock(); defer { lock.unlock() }
        guard let pcm else { lifetime.padding += 1; counts?.padding += 1; return }
        let peak = pcm.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int in
            var peak = 0
            for i in stride(from: 0, to: bytes.count - 1, by: 2) {
                let value = UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])
                peak = max(peak, abs(Int(Int16(bitPattern: value))))
            }
            return peak
        }
        lifetime.packets += 1
        lifetime.peak = max(peak, lifetime.peak)
        if peak >= 256 { lifetime.audible += 1 }
        counts?.packets += 1
        if peak >= 256 { counts?.audible += 1 }
        if peak > (counts?.peak ?? 0) { counts?.peak = peak }
    }
}

enum CallProbeMark: String {
    case cue, voice, uplink
}

enum CallProbeCheck: String, CaseIterable {
    case incomingVoiceRing
    case incomingVoiceUI
    case incomingVoiceAccept
    case incomingVoiceHookSwitch
    case incomingVideoRing
    case incomingVideoUI
    case incomingVideoAccept
    case incomingVideoHookSwitch
    case incomingPhoneRing
    case incomingPhoneUI
    case incomingPhoneAccept
    case incomingPhoneHookSwitch
    case outgoingVoiceRing
    case outgoingVoiceUI
    case outgoingVoiceAccept
    case outgoingVoiceHookSwitch
    case outgoingVideoRing
    case outgoingVideoUI
    case outgoingVideoAccept
    case outgoingVideoHookSwitch
    case outgoingPhoneRing
    case outgoingPhoneUI
    case outgoingPhoneAccept
    case outgoingPhoneHookSwitch
    case postHangupInput
    case postHangupMusic
    case lockKeepAlive
    case sessionStable

    var title: String {
        switch self {
        case .incomingVoiceRing: return "微信语音来电：车机铃声"
        case .incomingVoiceUI: return "微信语音来电：车机来电界面"
        case .incomingVoiceAccept: return "微信语音来电：锁屏接听后双向通话"
        case .incomingVoiceHookSwitch: return "微信语音来电：车机接听/挂断按键"
        case .incomingVideoRing: return "微信视频来电：车机铃声"
        case .incomingVideoUI: return "微信视频来电：车机来电界面"
        case .incomingVideoAccept: return "微信视频来电：锁屏接听后双向通话"
        case .incomingVideoHookSwitch: return "微信视频来电：车机接听/挂断按键"
        case .incomingPhoneRing: return "手机号来电：车机铃声"
        case .incomingPhoneUI: return "手机号来电：车机来电界面"
        case .incomingPhoneAccept: return "手机号来电：锁屏接听后双向通话"
        case .incomingPhoneHookSwitch: return "手机号来电：车机接听/挂断按键"
        case .outgoingVoiceRing: return "车机外呼微信语音：对方回铃音"
        case .outgoingVoiceUI: return "车机外呼微信语音：车机呼叫界面"
        case .outgoingVoiceAccept: return "车机外呼微信语音：接通后双向通话"
        case .outgoingVoiceHookSwitch: return "车机外呼微信语音：车机接听/挂断按键"
        case .outgoingVideoRing: return "车机外呼微信视频：对方回铃音"
        case .outgoingVideoUI: return "车机外呼微信视频：车机呼叫界面"
        case .outgoingVideoAccept: return "车机外呼微信视频：接通后双向通话"
        case .outgoingVideoHookSwitch: return "车机外呼微信视频：车机接听/挂断按键"
        case .outgoingPhoneRing: return "车机外呼手机号：对方回铃音"
        case .outgoingPhoneUI: return "车机外呼手机号：车机呼叫界面"
        case .outgoingPhoneAccept: return "车机外呼手机号：接通后双向通话"
        case .outgoingPhoneHookSwitch: return "车机外呼手机号：车机接听/挂断按键"
        case .postHangupInput: return "挂断后：语音输入退出"
        case .postHangupMusic: return "挂断后：音乐自动恢复"
        case .lockKeepAlive: return "锁屏 10 分钟：CarLife 保持连接"
        case .sessionStable: return "完整测试期间：CarLife 未断线"
        }
    }
}

enum CallProbeAction {
    case inspect
    case start, stop
    case resetChecks
    case heard(UUID, voice: Bool)
    case mark(UUID, CallProbeMark)
    case submit(UUID)
    case check(CallProbeCheck, passed: Bool)
}

/// 有限次 B 路径重开后仍停流，改用本次电话持续捕获验证过的 A 控制。
enum CallMicRecoveryPolicy {
    static func shouldFallbackToLegacy(recoveryCompleted: Bool, fallbackAlreadyRequested: Bool,
                                       secondsWithoutFramesAfterRecovery: TimeInterval) -> Bool {
        recoveryCompleted && !fallbackAlreadyRequested && secondsWithoutFramesAfterRecovery >= 2
    }
}

struct CallProbeStatus {
    var step: UUID?
    var prompt: String
    var detail = ""
    var report = ""
    var waitingForSubmit = false
    var manualChecks: [String: Bool] = [:]
    var observation = ""
}
