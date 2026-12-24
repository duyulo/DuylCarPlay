// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// 每次 SETUP 独立标识。相同类型甚至相同 connectionID 的重建也不是同一条流。
struct CarLifeAudioStream {
    enum Role: String { case media, alert, voice, telephony, other }
    enum Lane: Int, CaseIterable { case music = 3, prompt = 4, voice = 5 }

    let id = UUID()
    let role: Role
    let lane: Lane
    let rate: Int
    let channels: Int
    let uplink: CallUplinkMeter?

    init(type: Int, audioType: String, rate: Int, channels: Int, plan: Int, overrideChannel: Int,
         uplink: CallUplinkMeter? = nil) {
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
        if manual {
            lane = overrideChannel == 4 ? .prompt : .music
        } else if plan == 1 {
            lane = role == .alert ? .prompt : .music
        } else {
            switch role {
            case .media: lane = .music
            case .alert, .other: lane = .prompt
            case .voice, .telephony: lane = .voice
            }
        }
        // 经典方案和手动对照保留原格式；自动分流只转换音乐。
        let stereo48k = role == .media || manual || plan == 1
        self.rate = stereo48k ? 48_000 : rate
        self.channels = stereo48k ? 2 : channels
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
        guard counts != nil else { return }
        guard let pcm else { counts?.padding += 1; return }
        let peak = pcm.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int in
            var peak = 0
            for i in stride(from: 0, to: bytes.count - 1, by: 2) {
                let value = UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])
                peak = max(peak, abs(Int(Int16(bitPattern: value))))
            }
            return peak
        }
        counts?.packets += 1
        if peak >= 256 { counts?.audible += 1 }
        if peak > (counts?.peak ?? 0) { counts?.peak = peak }
    }
}

enum CallProbeMark: String {
    case cue, voice, uplink
}

enum CallProbeAction {
    case start, stop
    case heard(UUID, voice: Bool)
    case mark(UUID, CallProbeMark)
    case submit(UUID)
}

struct CallProbeStatus {
    var step: UUID?
    var prompt: String
    var detail = ""
    var report = ""
    var waitingForSubmit = false
}
