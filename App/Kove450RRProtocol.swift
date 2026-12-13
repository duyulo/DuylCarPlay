import Foundation

/// Dialect captured from the 450RR Isle of Man II original cluster (reported firmware 8.17).
/// This is NOT a codec auto-detection extension to the legacy Erya JPEG protocol.
enum Kove450RRProtocol {
    static let width = 640, height = 352, fps = 30
    // Local encoder policy, not a conversion of the unresolved OK tail field.
    static let encoderBitrate = 2_000_000
    static let maximumAccessUnitBytes = EryaProtocol.maximumPayload - 4
    static let maximumNALUnits = 256
    // A 3-byte source start code grows by at most 17 bytes: 12-byte envelope,
    // 4-byte timestamp, and one extra start-code byte. Bound the whole allocation.
    static let maximumWireBytes = maximumAccessUnitBytes + maximumNALUnits * 17

    struct Parameters: Equatable {
        let portraitWidth: Int, portraitHeight: Int
        let landscapeWidth: Int, landscapeHeight: Int
        let fps: Int, rawTail: Int
        let wire: Data

        func validate() throws {
            // Deliberately accept only the captured capability fingerprint. 2000 is not
            // treated as an H.264 enum or as a proven kbps value.
            guard portraitWidth == 640, portraitHeight == 352,
                  landscapeWidth == 640, landscapeHeight == 352, fps == 30, rawTail == 2000 else {
                throw TailingError.protocolFailure("450RR 曼岛Ⅱ参数与已验证抓包不符，请导出诊断日志")
            }
        }
        var diagnostic: String {
            "OK hex=\(wire.map { String(format: "%02X", $0) }.joined(separator: " ")) portrait=\(portraitWidth)x\(portraitHeight) landscape=\(landscapeWidth)x\(landscapeHeight) fps=\(fps) rawTail=\(rawTail) (meaning unresolved)"
        }
    }
    enum Reply { case parameters(Parameters), event([String: Any]) }

    static func read(_ read: (Int) throws -> Data) throws -> Reply {
        func exact(_ count: Int) throws -> Data {
            let data = try read(count)
            guard data.count == count else { throw TailingError.protocolFailure("450RR 响应截断") }
            return data
        }
        let prefix = try exact(2)
        if prefix == Data([0x4f, 0x4b]) {
            let rest = try exact(11), b = [UInt8](rest)
            func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
            return .parameters(Parameters(portraitWidth: u16(0), portraitHeight: u16(2),
                landscapeWidth: u16(4), landscapeHeight: u16(6), fps: Int(b[8]), rawTail: u16(9), wire: prefix + rest))
        }
        // No ACK is required. Bounded parsing permits diagnostics if the peer sends one.
        guard prefix == Data([0xaa, 0xbb]) else { throw TailingError.protocolFailure("450RR 响应帧头不匹配") }
        let h = [UInt8](try exact(10))
        guard h[0] == 0xcc, h[1] == 0x0f else { throw TailingError.protocolFailure("450RR 响应功能不匹配") }
        let length = (0..<4).reduce(UInt32(0)) { $0 | UInt32(h[6 + $1]) << (8 * $1) }
        guard length > 0, length <= 4096 else { throw TailingError.protocolFailure("450RR 响应长度异常") }
        guard let json = try JSONSerialization.jsonObject(with: exact(Int(length))) as? [String: Any] else {
            throw TailingError.protocolFailure("450RR 响应 JSON 异常")
        }
        return .event(json)
    }

    // Official 0x04 advertises the source short/long edges; 0x06 follows orientation.
    // We advertise the fitted CarPlay canvas, not the capture phone's 1170x2532 screen.
    // This canvas was verified on one original 450RR Isle of Man II cluster.
    // This does not establish the meaning of the source fields on other firmware.
    static func start() -> Data { EryaProtocol.start(width: width, height: height) }
    static func periodic() -> Data {
        EryaProtocol.packet(6, payload: Data([0x80, 0x02, 0x60, 0x01]))
    }

    /// One Erya packet per NAL, all NALs of an access unit sharing the same timestamp.
    /// Captured bytes 4...7 are ZERO throughout; do not import MOTO-HUB's seq/checksum.
    static func video(_ annexB: Data, milliseconds: UInt32) throws -> (wire: Data, types: [UInt8]) {
        guard !annexB.isEmpty, annexB.count <= maximumAccessUnitBytes else {
            throw TailingError.protocolFailure("450RR H.264 长度异常")
        }
        // Count start codes before materializing NAL Data objects. The shared AnnexB
        // parser has a larger, general-purpose limit; do not change its other users.
        let bytes = [UInt8](annexB)
        var starts: [(offset: Int, size: Int)] = []
        var offset = 0
        while offset + 2 < bytes.count {
            var size = 0
            if bytes[offset] == 0, bytes[offset + 1] == 0 {
                if bytes[offset + 2] == 1 { size = 3 }
                else if offset + 3 < bytes.count, bytes[offset + 2] == 0, bytes[offset + 3] == 1 { size = 4 }
            }
            if size != 0 {
                guard starts.count < maximumNALUnits else { throw TailingError.protocolFailure("450RR NAL 数量异常") }
                starts.append((offset, size)); offset += size
            } else { offset += 1 }
        }
        guard let first = starts.first, bytes[..<first.offset].allSatisfy({ $0 == 0 }) else {
            throw TailingError.protocolFailure("450RR Annex-B 起始码异常")
        }
        var ranges: [Range<Int>] = [], totalWireBytes = 0
        for index in starts.indices {
            let begin = starts[index].offset + starts[index].size
            let end = index + 1 < starts.count ? starts[index + 1].offset : bytes.count
            guard begin < end else { throw TailingError.protocolFailure("450RR H.264 空 NAL") }
            let first = bytes[begin]
            let type = first & 31
            // This sender packetizes single-layer Main video. EOS/EOSTREAM may
            // consist of a header alone; a picture or parameter set cannot.
            guard first & 0x80 == 0, (1...12).contains(type),
                  end - begin > 1 || type == 10 || type == 11 else {
                throw TailingError.protocolFailure("450RR H.264 NAL 异常")
            }
            let nalBytes = end - begin
            // Check the ACTUAL payload (timestamp + normalized start code + NAL)
            // before EryaProtocol.packet's legacy precondition can be reached.
            guard nalBytes <= EryaProtocol.maximumPayload - 8 else {
                throw TailingError.protocolFailure("450RR NAL 封包长度超限")
            }
            let packetBytes = 12 + 8 + nalBytes
            guard packetBytes <= maximumWireBytes - totalWireBytes else {
                throw TailingError.protocolFailure("450RR AU 封包总长度超限")
            }
            totalWireBytes += packetBytes
            ranges.append(begin..<end)
        }
        var wire = Data(), types: [UInt8] = []
        wire.reserveCapacity(totalWireBytes); types.reserveCapacity(ranges.count)
        for range in ranges {
            var body = Data()
            body.reserveCapacity(8 + range.count)
            EryaProtocol.appendLE(milliseconds, to: &body)
            body.append(contentsOf: [0, 0, 0, 1]); body.append(contentsOf: bytes[range])
            wire.append(EryaProtocol.packet(0, payload: body))
            types.append(bytes[range.lowerBound] & 31)
        }
        return (wire, types)
    }
}
