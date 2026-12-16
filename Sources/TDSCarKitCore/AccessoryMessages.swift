import Foundation

/// iAP2 accessory identification and wireless session request fields.
public enum AccessoryMessages {
    public struct WiFi {
        public let ssid: String
        public let password: String
        public let channel: UInt8
        public init(ssid: String, password: String, channel: UInt8 = 36) throws {
            guard (1...32).contains(ssid.utf8.count), !ssid.contains("\0"),
                  password.isEmpty || ((8...63).contains(password.utf8.count) && !password.contains("\0")),
                  (1...196).contains(channel) else {
                throw ProtocolError.malformed("Wi-Fi name, password or channel")
            }
            self.ssid = ssid; self.password = password; self.channel = channel
        }
    }
    private static func string(_ id: UInt16, _ value: String) -> IAP2Parameter {
        IAP2Parameter(id: id, value: Data(value.utf8) + Data([0]))
    }
    private static func group(_ id: UInt16, _ values: [IAP2Parameter]) throws -> IAP2Parameter {
        IAP2Parameter(id: id, value: try values.reduce(into: Data()) { $0.append(try $1.encoded()) })
    }
    /// Identification declaration levels, mirroring Crelay 1.7.7 (binary
    /// evidence 2026-12-14: IdentificationExtension with nextLower, labels
    /// "仅 CarPlay 基础识别（0x4301/0x4300）" / "基础识别 + 扩展消息列表
    /// （不带参数 30）", log "idps_tx level=%@ sent6=[%@] recv7=[%@]",
    /// on 0x1D03 "降一档到{3}重发0x1D01"). The parameter-30 component
    /// levels are not implemented: their group structure is unconfirmed.
    public enum IdentificationExtension: Int, CaseIterable {
        case basic = 0
        case componentOnly = 1
        case messageLists = 2
        case messageListsAndComponent = 3
        /// Crelay four tiers (declaresComponent/declaresMessageLists,
        /// labels below). 1.9.4 starts at the richest tier and
        /// downgrades one step per 0x1D03: dashboard updates never
        /// arrived on 1.9.2/1.9.3 and the tail log could not show
        /// whether identification fell back to basic (subscription
        /// skipped) or the RouteGuidance component declaration
        /// (parameter 30) was missing while the 0x5200 subscription
        /// referenced an undeclared componentID. Trying richest
        /// first with the downgrade chain covers both; basic still
        /// connects exactly as before.
        public var declaresComponent: Bool { self == .componentOnly || self == .messageListsAndComponent }
        public var declaresMessageLists: Bool { self == .messageLists || self == .messageListsAndComponent }
        public var nextLower: IdentificationExtension? {
            rawValue > 0 ? IdentificationExtension(rawValue: rawValue - 1) : nil
        }
        public var label: String {
            switch self {
            case .basic: return "仅 CarPlay 基础识别（0x4301/0x4300）"
            case .componentOnly: return "基础识别 + 参数 30 组件声明（不动消息列表）"
            case .messageLists: return "基础识别 + 扩展消息列表（不带参数 30）"
            case .messageListsAndComponent: return "基础识别 + 参数 30 + 扩展消息列表"
            }
        }
        /// Messages the accessory sends (parameter 6): 0x5000
        /// StartNowPlayingUpdates and 0x5200 StartRouteGuidanceUpdates
        /// are accessory-to-device (OpenXPlay table agrees: sent has
        /// 5000/5200, received has 5001/5201/5202). 1.8.7 and earlier
        /// had the pair swapped, so iOS rejected this level with
        /// 0x1D03 (0006:50015201, 0007:52005000, real-car log
        /// 2026-12-16) and every session fell back to basic. Never list auth
        /// (0xAAxx) or identification (0x1Dxx) messages: iOS rejects them
        /// with 0x1D03 (device evidence 2026-12-14, 1.4.6).
        public var sentMessages: [UInt16] {
            switch self {
            case .basic, .componentOnly: return [0x4301]
            case .messageLists, .messageListsAndComponent: return [0x4301, 0x5000, 0x5002, 0x5200, 0x5203]
            }
        }
        /// Messages the accessory receives (parameter 7).
        public var receivedMessages: [UInt16] {
            switch self {
            case .basic, .componentOnly: return [0x4300]
            case .messageLists, .messageListsAndComponent: return [0x4300, 0x5001, 0x5201, 0x5202]
            }
        }
    }
    public static func identification(name: String, deviceID: String,
                                      extension level: IdentificationExtension = .basic) throws -> IAP2Message {
        let mac = deviceID.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard mac.count == 6 else { throw ProtocolError.malformed("accessory device ID") }
        // Parameters 6/7 declare the iAP2 messages this accessory sends and
        // receives (uint16 big-endian list). Only the CarPlay session
        // messages belong here: 1.4.5 also listed the auth/identification
        // messages and iOS rejected identification (0x1D03, fields
        // 0006:1D01, 0007:1D001D021D03) on device 2026-12-14. The original
        // [0x43,1]/[0x43,0] bytes were exactly [0x4301]/[0x4300] and were
        // accepted (0x1D02); keep that proven content.
        func messageList(_ ids: [UInt16]) -> Data {
            ids.reduce(into: Data()) { $0.append(UInt8($1 >> 8)); $0.append(UInt8($1 & 0xff)) }
        }
        var fields = [string(0, name), string(1, "CP-Receiver-1"), string(2, "OEM"), string(3, "SN000001"),
            string(4, "1.0.0"), string(5, "1.0.0"),
            IAP2Parameter(id: 6, value: messageList(level.sentMessages)),
            IAP2Parameter(id: 7, value: messageList(level.receivedMessages)),
            IAP2Parameter(id: 8, value: Data([0])), IAP2Parameter(id: 9, value: Data([0, 0])),
            string(12, "en"), string(13, "en")]
        fields.append(try group(16, [IAP2Parameter(id: 0, value: Data([0, 1])), string(1, "USBHost"),
            IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 3, value: Data([1])), IAP2Parameter(id: 4, value: Data())]))
        fields.append(try group(17, [IAP2Parameter(id: 0, value: Data([0, 2])), string(1, "Bluetooth"),
            IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 3, value: Data(mac))]))
        fields.append(try group(24, [IAP2Parameter(id: 0, value: Data([0, 3])), string(1, "WiFiCarPlay"),
            IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 4, value: Data())]))
        if level.declaresComponent {
            // Parameter 30 component declaration, OpenXPlay table
            // shape: component identifier 1, name RouteGuidance.
            // The 0x5200 subscription references componentID 1;
            // before 1.9.4 it referenced 42, declared nowhere.
            fields.append(try group(30, [IAP2Parameter(id: 0, value: Data([0, 1])),
                string(1, "RouteGuidance"), IAP2Parameter(id: 2, value: Data())]))
        }
        return IAP2Message(id: 0x1d01, parameters: fields)
    }
    /// OpenXPlay 会话层识别整表复刻 (1.6.4 B)
    /// (unknown2.md: param6 15 ids, param7 13 ids, no params 8/9/16,
    /// param10 org.openxplay.receiver group, param30 route-guidance
    /// group, param17 Bluetooth sub4 fixed MAC 02:4F:58:50:00:01,
    /// param24 WiFi group). Group sub-structures and name/model values
    /// unconfirmed; 0x1D03 falls back to the normal table in the probe.
    public static func identificationOpenXPlay(name: String, ssid: String,
                                               language: String = "zh-Hans") throws -> IAP2Message {
        func messageList(_ ids: [UInt16]) -> Data {
            ids.reduce(into: Data()) { $0.append(UInt8($1 >> 8)); $0.append(UInt8($1 & 0xff)) }
        }
        let sent: [UInt16] = [0x5000, 0x5002, 0x5200, 0x5203, 0xAE00, 0xAE02, 0x4157, 0x4159,
                              0x4154, 0x4156, 0x4301, 0x6800, 0x6802, 0x6803, 0x5703]
        let received: [UInt16] = [0xEA00, 0xEA01, 0x5001, 0x5201, 0x5202, 0xAE01, 0x4158, 0x4155,
                                  0x4300, 0x6801, 0x4E0D, 0x4E0E, 0x5702]
        var fields = [string(0, name), string(1, "CP-Receiver-1"), string(2, "OEM"), string(3, "SN000001"),
            string(4, "1.0.0"), string(5, "1.0.0"),
            IAP2Parameter(id: 6, value: messageList(sent)),
            IAP2Parameter(id: 7, value: messageList(received)),
            string(12, language), string(13, language)]
        fields.append(try group(10, [string(0, "org.openxplay.receiver")]))
        fields.append(try group(17, [IAP2Parameter(id: 0, value: Data([0, 1])), string(1, "Bluetooth"),
            IAP2Parameter(id: 2, value: Data()),
            IAP2Parameter(id: 4, value: Data([0x02, 0x4F, 0x58, 0x50, 0x00, 0x01]))]))
        fields.append(try group(24, [IAP2Parameter(id: 0, value: Data([0, 2])),
            string(1, ssid.isEmpty ? "WiFiCarPlay" : ssid),
            IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 4, value: Data())]))
        fields.append(try group(30, [IAP2Parameter(id: 0, value: Data([0, 1])),
            string(1, "RouteGuidance"), IAP2Parameter(id: 2, value: Data())]))
        return IAP2Message(id: 0x1d01, parameters: fields)
    }
    public static func startSession(address: String, port: UInt16, deviceID: String, wifi: WiFi? = nil) throws -> IAP2Message {
        // sendCarPlayStartSessionManual calls appendU32TLV for parameter 2.
        let portBytes = Data([0, 0, UInt8(truncatingIfNeeded: port >> 8), UInt8(truncatingIfNeeded: port)])
        var fields = [try group(0, [string(0, address)])]
        if let wifi {
            // Wireless group with single-byte channel and security fields.
            fields.append(try group(1, [string(0, wifi.ssid), string(1, wifi.password),
                IAP2Parameter(id: 2, value: Data([wifi.channel])), string(3, address),
                IAP2Parameter(id: 4, value: Data([wifi.password.isEmpty ? 0 : 2]))]))
        }
        fields += [IAP2Parameter(id: 2, value: portBytes), string(3, deviceID), string(4, ""), string(5, "509.11")]
        return IAP2Message(id: 0x4301, parameters: fields)
    }
}
