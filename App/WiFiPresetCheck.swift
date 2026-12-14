import Foundation
import NetworkExtension
import SystemConfiguration.CaptiveNetwork

/// Wi-Fi 预设一致性验证（参考 OpenXPlay 的预设/实际网络核对思路）。
/// 只警告、不阻断启动：实际 SSID 与预设不一致时主界面明示并打日志，
/// 用户仍可继续连接。读不到 SSID（无定位权限/无 wifi-info entitlement/
/// 未连 Wi-Fi）时显示「无法读取」，同样不阻断。
enum WiFiPresetCheck {
    enum Result: Equatable {
        case match(preset: String, current: String)
        case mismatch(preset: String, current: String)
        case unknown(preset: String, reason: String)
        case noPreset(current: String?)
    }

    /// 纯逻辑判定（模拟脚本复刻此规则）：SSID 大小写敏感，
    /// 仅忽略首尾空白；current 为 nil/空视为读不到。
    static func evaluate(preset: String?, current: String?, unknownReason: String = "无法读取当前 Wi-Fi") -> Result {
        let presetName = preset?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let currentName = current?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !presetName.isEmpty else {
            return .noPreset(current: (currentName?.isEmpty == false) ? currentName : nil)
        }
        guard let currentName, !currentName.isEmpty else {
            return .unknown(preset: presetName, reason: unknownReason)
        }
        return currentName == presetName
            ? .match(preset: presetName, current: currentName)
            : .mismatch(preset: presetName, current: currentName)
    }

    /// 读取当前连接的 Wi-Fi SSID。优先 NEHotspotNetwork.fetchCurrent，
    /// 失败时回退 CNCopyCurrentNetworkInfo。两者都需要定位授权
    /// （或 hotspot-configuration/VPN entitlement）+ wifi-info entitlement；
    /// 条件不满足时 completion(nil)，由调用方按 unknown 展示。
    static func fetchCurrentSSID(completion: @escaping (String?) -> Void) {
        NEHotspotNetwork.fetchCurrent { network in
            if let ssid = network?.ssid, !ssid.isEmpty {
                completion(ssid)
            } else {
                completion(captiveNetworkSSID())
            }
        }
    }

    private static func captiveNetworkSSID() -> String? {
        guard let interfaces = CNCopySupportedInterfaces() as? [String] else { return nil }
        for interface in interfaces {
            guard let info = CNCopyCurrentNetworkInfo(interface as CFString) as? [String: Any],
                  let ssid = info[kCNNetworkInfoKeySSID as String] as? String,
                  !ssid.isEmpty else { continue }
            return ssid
        }
        return nil
    }
}

extension WiFiPresetCheck.Result {
    /// 主界面/设置页一行状态文案。
    var summaryText: String {
        switch self {
        case let .match(preset, current):
            return CWL("当前 Wi-Fi「{1}」与预设「{2}」一致", [current, preset])
        case let .mismatch(preset, current):
            return CWL("警告：当前 Wi-Fi「{1}」与预设「{2}」不一致，可继续启动", [current, preset])
        case let .unknown(preset, reason):
            return CWL("当前 Wi-Fi {1}，无法与预设「{2}」核对，可继续启动", [reason, preset])
        case let .noPreset(current):
            if let current {
                return CWL("当前 Wi-Fi「{1}」，尚未设置预设", [current])
            }
            return CWL("尚未设置 Wi-Fi 预设")
        }
    }

    /// 运行日志一行（实际 SSID、预设 SSID 都打出来）。
    var logText: String {
        switch self {
        case let .match(preset, current):
            return "Wi-Fi 预设校验：一致（实际 \(current)，预设 \(preset)）"
        case let .mismatch(preset, current):
            return "Wi-Fi 预设校验：不一致（实际 \(current)，预设 \(preset)），仅警告不阻断"
        case let .unknown(preset, reason):
            return "Wi-Fi 预设校验：\(reason)（预设 \(preset)），仅警告不阻断"
        case let .noPreset(current):
            return "Wi-Fi 预设校验：未设置预设（实际 \(current ?? "无法读取")）"
        }
    }

    var isWarning: Bool {
        if case .mismatch = self { return true }
        return false
    }
}
