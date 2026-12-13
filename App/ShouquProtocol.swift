import Foundation

/// Wire facts from the user-provided Shouqu protocol/capture package (2026-11-27).
/// No captured device identifier, RSA proof, app assets or reference source is bundled.
enum ShouquProtocol {
    static let width = 480, height = 208
    static let maximumJPEGBytes = 40 * 1024
    static let maximumSQVideoBytes = 200 * 1024
    static let package = "com.skymotor.wujie" // Instrument client protocol identifier.
    static var hello: Data {
        get throws {
            let body = Data("{\n  \"packageName\" : \"com.skymotor.wujie\",\n  \"phoneType\" : \"iOS\"\n}".utf8)
            return try TailingProtocol.control(0x70000010, payload: body)
        }
    }
    static func readSQControl(_ read: (Int) throws -> Data) throws -> TailingProtocol.Control {
        let header = try read(16)
        guard header.count == 16 else { throw TailingError.protocolFailure("首驱 SQ 控制头截断") }
        let length = Int(header.uint32LE(4))
        guard (16...8192).contains(length) else { throw TailingError.protocolFailure("首驱 SQ 控制帧长度无效") }
        let payload = try read(length - 16)
        guard payload.count == length - 16 else { throw TailingError.protocolFailure("首驱 SQ 控制载荷截断") }
        return .init(command: header.uint32LE(0), identifier: header.uint32LE(12), payload: payload)
    }

    static func sqControl(_ command: UInt32, identifier: UInt32, payload: Data, endingSession: Bool = false) throws -> Data {
        guard payload.count <= 8192 - 16 else { throw TailingError.protocolFailure("首驱 SQ 控制帧过长") }
        let size = UInt32(16 + payload.count)
        let tag: UInt32
        let sequence: UInt32
        switch command {
        case 0x10011: tag = 0x10516; sequence = 0
        case 0x10451: tag = 0x104ce; sequence = 0
        case 0x10001, 0x70000020, 0x10041, 0x20001: tag = command ^ size; sequence = 0
        case 0x103e1: tag = 0x103e0; sequence = identifier
        case 0x204c0: tag = 0x204ef; sequence = identifier
        case 0x20490: tag = 0x204b2; sequence = identifier
        case 0x20020: tag = 0x2007c; sequence = identifier
        case 0x20210: tag = 0x2023d; sequence = identifier
        case 0x201e0: tag = endingSession ? 0x201c6 : 0x201c5; sequence = identifier
        case 0x200e0: tag = 0x200c0; sequence = identifier
        default: tag = command ^ size; sequence = identifier
        }
        var packet = Data()
        for field in [command, size, tag, sequence] { packet.appendLE(field) }
        packet.append(payload)
        return packet
    }

    static func sqVideoResponse(_ frame: Data?) throws -> Data {
        if let frame {
            guard frame.count > 4, frame.count <= maximumSQVideoBytes, frame.starts(with: [0, 0, 0, 1]) else {
                throw TailingError.protocolFailure("首驱 SQ H.264 访问单元无效或超过 200 KiB")
            }
        }
        var packet = Data()
        packet.appendLE(UInt32(frame?.count ?? 0))
        if let frame { packet.append(frame) }
        return packet
    }

    static func viewHandshake(_ request: Data) throws -> Data {
        // These four bytes are an echoed handshake field, not a proven resolution declaration.
        guard request.count >= 4 else {
            throw TailingError.protocolFailure("首驱握手回显字段不足4字节")
        }
        var result = Data([1,0,0,0]); result.append(request.prefix(4)); result.append(contentsOf: [1,0,0,0])
        return result
    }
    static func validateViewArea(_ payload: Data) throws {
        guard let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let config = object["viewAreaConfig"] as? [String: Any],
              let areas = config["viewAreas"] as? [[String: Any]], let area = areas.first,
              (area["width"] as? NSNumber)?.intValue == width,
              (area["height"] as? NSNumber)?.intValue == height else {
            throw TailingError.protocolFailure(CWL("首驱视区配置缺失或分辨率与当前 Profile 不符。"))
        }
    }
    static func jpeg5ViewSize(_ payload: Data) throws -> (width: Int, height: Int) {
        let object = try TailingProtocol.object(payload)
        let config = object["viewAreaConfig"] as? [String: Any]
        let area = (config?["viewAreas"] as? [[String: Any]])?.first
        guard let width = area?["width"] as? Int, let height = area?["height"] as? Int,
              width == 800, (400...480).contains(height) else {
            throw TailingError.protocolFailure("首驱 5 寸 JPEG 视区尺寸不受支持")
        }
        return (width, height)
    }
    static func pushMediaConfiguration(_ payload: Data) throws -> (width: Int, height: Int, reply: Data) {
        guard payload.count >= 4 else { throw TailingError.protocolFailure("首驱推流媒体配置过短") }
        let width = Int(payload.uint16LE(0)) & ~1
        let height = (Int(payload.uint16LE(2)) + 1) & ~1
        guard width == 1024, (480...576).contains(height) else {
            throw TailingError.protocolFailure("首驱 6.2 寸 H.264 协商尺寸不受支持")
        }
        let rawEncoder = payload.count >= 12 ? payload.uint32LE(8) : 0
        var reply = Data()
        reply.appendLE(rawEncoder == 0 ? UInt32(2) : rawEncoder)
        reply.appendLE(UInt16(width))
        reply.appendLE(UInt16(height))
        reply.append(payload.count >= 30 ? payload[29] : 0)
        return (width, height, reply)
    }
    static func viewAccepted() -> Data { Data("{\"viewAreaConfig\":{\"state\":0}}".utf8) }
    static func imageResponse(_ jpeg: Data?) throws -> Data {
        var result = Data()
        if let jpeg {
            guard jpeg.count >= 4, jpeg.count <= maximumJPEGBytes,
                  jpeg.starts(with: [255,216]), jpeg.suffix(2) == Data([255,217]) else {
                throw TailingError.protocolFailure(CWL("首驱 JPEG 不完整或超过 40 KiB。"))
            }
            result.appendLE(UInt32(jpeg.count)); result.append(jpeg)
        } else { result.appendLE(UInt32(0)) }
        return result
    }
}

struct ShouquPorts {
    var control: UInt16 = 10922
    var view: UInt16 = 10711
    var image: UInt16 = 10710
    var hello: UInt16 = 10930
    var media: UInt16 = 10921
    var video: UInt16 = 10920
}
