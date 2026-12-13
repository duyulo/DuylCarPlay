#if os(iOS) && !targetEnvironment(macCatalyst)
import ActivityKit
import Foundation

@available(iOS 16.2, *)
struct ProjectionActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var phase: Phase
        var battery: [String] = []
        var showsBattery = false
    }

    enum Phase: String, Codable, Hashable {
        case connecting, video, reconnecting, battery

        var symbol: String {
            switch self {
            case .battery: "battery.50"
            case .connecting: "wifi"
            case .video: "car.side.fill"
            case .reconnecting: "arrow.clockwise"
            }
        }
    }

    let output: String
    let startedAt: Date
}
#endif
