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

    init(type: Int, audioType: String, rate: Int, channels: Int, plan: Int, overrideChannel: Int) {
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
