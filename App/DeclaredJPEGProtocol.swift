import Foundation

/// A bounded declarative format for TCP/UDP control exchanges and UDP video packetization.
struct DeclaredJPEGProtocol: Codable, Equatable {
    struct OffsetBytes: Codable, Equatable {
        let offset: Int
        let hex: String
    }

    struct LengthField: Codable, Equatable {
        let headerBytes: Int
        let offset: Int
        let bytes: Int
        let bigEndian: Bool
        let adjustment: Int?
    }

    struct Reply: Codable, Equatable {
        let bytes: Int
        let prefixHex: String
        let suffixHex: String?
        let lengthField: LengthField?
        let minimumBytes: Bool?
        let match: [OffsetBytes]?
        let counterOffset: Int?
    }

    struct Exchange: Codable, Equatable {
        let sendHex: String
        let sendTemplate: [String]?
        let reply: Reply?
        let waitMilliseconds: Int?
    }

    struct Heartbeat: Codable, Equatable {
        let intervalMilliseconds: Int
        let exchange: Exchange
    }

    struct Display: Codable, Equatable {
        let width: Int
        let height: Int
        let fps: Int

        var isSupported: Bool {
            (160...1920).contains(width) && (160...1920).contains(height) && (1...30).contains(fps)
                && width * height <= 1920 * 1080
        }
    }

    struct DisplayReply: Codable, Equatable {
        let step: Int
        let widthOffset: Int
        let heightOffset: Int
        let fpsOffset: Int?
        let bigEndian: Bool
    }

    let version: Int
    let start: [Exchange]
    let heartbeat: Heartbeat?
    let end: Exchange?
    let output: Display
    let displayReply: DisplayReply?
    let chunkBytes: Int
    let frameLimit: Int
    let packetHeader: [String]
    let packetTrailer: [String]?
    let udpControl: Bool?
    let passthroughH264: Bool?
    let h264Bitrate: Int?
    var usesH264: Bool { passthroughH264 == true || h264Bitrate != nil }
    let repeatKeyframe: Bool?
    let initialSequence: UInt32?
    let coalesceStartWrites: Bool?
    let startTimeoutMilliseconds: Int?

    enum Failure: LocalizedError {
        case invalid, unexpectedReply
        var errorDescription: String? {
            switch self {
            case .invalid: return CWL("声明式仪表协议参数无效。")
            case .unexpectedReply: return CWL("仪表应答与导入的协议预设不匹配。")
            }
        }
    }

    fileprivate enum Field: String {
        case frame, offset, frameBytes, chunkBytes, chunkIndex, chunkCount, sum8, packetSum8, crc16CCITT
        case counter, packet, timestamp, timestampExtension, marker, pictureFlags, frameCRC16Modbus
        case year, fullYear, month, day, hour, minute, second
    }

    fileprivate enum Word: String {
        case u8, u16be, u16le, u32be, u32le
        var bytes: Int {
            switch self {
            case .u8: return 1
            case .u16be, .u16le: return 2
            case .u32be, .u32le: return 4
            }
        }

        func encode(_ value: UInt32) -> Data {
            let ordered = self == .u16le || self == .u32le ? value.littleEndian : value.bigEndian
            return withUnsafeBytes(of: ordered) { Data(self == .u16le || self == .u32le ? $0.prefix(bytes) : $0.suffix(bytes)) }
        }
    }

    fileprivate enum Token {
        case literal(Data)
        case fieldToken(Word, Field, addend: UInt32, sliceOffset: Int)
    }

    static func bytes(_ hex: String) throws -> Data {
        let text = hex.utf8.filter { $0 != 32 && $0 != 9 && $0 != 10 && $0 != 13 }
        guard text.count.isMultiple(of: 2), text.count <= 1024 else { throw Failure.invalid }
        func digit(_ char: UInt8) throws -> UInt8 {
            switch char {
            case 48...57: return char - 48
            case 65...70: return char - 55
            case 97...102: return char - 87
            default: throw Failure.invalid
            }
        }
        return try Data(stride(from: 0, to: text.count, by: 2).map { try (digit(text[$0]) << 4) | digit(text[$0 + 1]) })
    }

    func validate() throws {
        guard version == 1, (0...6).contains(start.count), !start.isEmpty || heartbeat != nil, output.isSupported,
              (256...1452).contains(chunkBytes), (1024...(usesH264 ? 2_097_152 : 131_072)).contains(frameLimit),
              packetHeader.count <= 24, (1500...8000).contains(startTimeoutMilliseconds ?? 1500),
              h264Bitrate.map({ (100_000...12_000_000).contains($0) }) ?? true else { throw Failure.invalid }
        for exchange in start + [heartbeat?.exchange, end].compactMap({ $0 }) {
            guard try exchange.sendTemplate != nil || !Self.bytes(exchange.sendHex).isEmpty,
                  (0...1000).contains(exchange.waitMilliseconds ?? 0) else { throw Failure.invalid }
            _ = try exchange.sendTemplate.map { try compile($0, maxBytes: 512) }
            if let reply = exchange.reply {
                let prefix = try Self.bytes(reply.prefixHex)
                let suffixCount = try Self.bytes(reply.suffixHex ?? "").count
                guard (1...512).contains(reply.bytes), !prefix.isEmpty, prefix.count <= reply.bytes,
                      suffixCount <= reply.bytes,
                      reply.counterOffset.map({ $0 >= 0 && $0 <= reply.bytes - 4 }) ?? true else { throw Failure.invalid }
                if let frame = reply.lengthField {
                    guard udpControl != true,
                          (1...64).contains(frame.headerBytes),
                          frame.headerBytes <= reply.bytes,
                          [1, 2, 4].contains(frame.bytes),
                          frame.offset >= 0, frame.offset + frame.bytes <= frame.headerBytes,
                          (-64...64).contains(frame.adjustment ?? 0) else { throw Failure.invalid }
                }
                if let matches = reply.match {
                    guard matches.count <= 8 else { throw Failure.invalid }
                    for item in matches {
                        let expected = try Self.bytes(item.hex)
                        guard !expected.isEmpty, item.offset >= 0, item.offset + expected.count <= reply.bytes else {
                            throw Failure.invalid
                        }
                    }
                }
            }
        }
        if let heartbeat, !(500...30_000).contains(heartbeat.intervalMilliseconds) { throw Failure.invalid }
        if let displayReply {
            guard start.indices.contains(displayReply.step), let reply = start[displayReply.step].reply,
                  (0..<reply.bytes).contains(displayReply.widthOffset), displayReply.widthOffset < reply.bytes - 1,
                  (0..<reply.bytes).contains(displayReply.heightOffset), displayReply.heightOffset < reply.bytes - 1,
                  displayReply.fpsOffset.map({ (0..<reply.bytes).contains($0) }) ?? true else { throw Failure.invalid }
        }
    }

    func controlBytes(_ exchange: Exchange, counter: UInt32, now: Date = Date(), calendar: Calendar = .current) throws -> Data {
        guard let template = exchange.sendTemplate else { return try Self.bytes(exchange.sendHex) }
        let date = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        var buffer = Data()
        Self.append(try compile(template, maxBytes: 512), to: &buffer) { field, data, sliceOffset in
            switch field {
            case .counter: return counter
            case .year: return UInt32(max(0, date.year ?? 0) % 100)
            case .fullYear: return UInt32(max(0, date.year ?? 0))
            case .month: return UInt32(date.month ?? 0)
            case .day: return UInt32(date.day ?? 0)
            case .hour: return UInt32(date.hour ?? 0)
            case .minute: return UInt32(date.minute ?? 0)
            case .second: return UInt32(date.second ?? 0)
            case .packetSum8: return UInt32(data.dropFirst(sliceOffset).reduce(UInt8(0), &+))
            default: return 0
            }
        }
        return buffer
    }

    private static func append(_ tokens: [Token], to buffer: inout Data, value: (Field, Data, Int) -> UInt32) {
        for token in tokens {
            switch token {
            case .literal(let bytes):
                buffer.append(bytes)
            case .fieldToken(let word, let field, let addend, let sliceOffset):
                buffer.append(word.encode(value(field, buffer, sliceOffset) &+ addend))
            }
        }
    }

    private func compile(_ template: [String], maxBytes: Int) throws -> [Token] {
        guard template.count <= 32 else { throw Failure.invalid }
        var result: [Token] = []
        var length = 0
        for item in template {
            let parts = item.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { throw Failure.invalid }
            if parts[0] == "hex" {
                let bytes = try Self.bytes(String(parts[1]))
                length += bytes.count
                result.append(.literal(bytes))
            } else {
                guard let word = Word(rawValue: String(parts[0])) else { throw Failure.invalid }
                let expression = String(parts[1])
                var fieldName = expression
                var addend: UInt32 = 0
                var sliceOffset = 0
                if let atIndex = expression.firstIndex(of: "@") {
                    fieldName = String(expression[..<atIndex])
                    let offsetText = String(expression[expression.index(after: atIndex)...])
                    guard !offsetText.isEmpty, offsetText.allSatisfy(\.isNumber),
                          let parsedOffset = Int(offsetText), (0...512).contains(parsedOffset) else {
                        throw Failure.invalid
                    }
                    sliceOffset = parsedOffset
                } else if let plusIndex = expression.firstIndex(of: "+") {
                    fieldName = String(expression[..<plusIndex])
                    let addendText = String(expression[expression.index(after: plusIndex)...])
                    guard !addendText.isEmpty, addendText.allSatisfy(\.isNumber),
                          let parsedAddend = UInt32(addendText), parsedAddend <= 65_535 else {
                        throw Failure.invalid
                    }
                    addend = parsedAddend
                }
                guard let field = Field(rawValue: fieldName),
                      sliceOffset == 0 || field == .packetSum8 else {
                    throw Failure.invalid
                }
                let unbounded: Bool
                let largest: UInt64
                switch field {
                case .frame, .counter, .packet, .timestamp:
                    unbounded = true
                    largest = 0
                case .timestampExtension:
                    unbounded = false
                    largest = 2047
                case .marker, .pictureFlags, .packetSum8, .sum8, .year, .month, .day, .hour, .minute, .second:
                    unbounded = false
                    largest = 255
                case .fullYear:
                    unbounded = false
                    largest = 9999
                case .frameCRC16Modbus, .crc16CCITT:
                    unbounded = false
                    largest = 65_535
                case .offset, .frameBytes:
                    unbounded = false
                    largest = UInt64(frameLimit)
                case .chunkBytes:
                    unbounded = false
                    largest = UInt64(chunkBytes)
                case .chunkCount, .chunkIndex:
                    unbounded = false
                    largest = UInt64((frameLimit + chunkBytes - 1) / chunkBytes)
                }
                if !unbounded && largest + UInt64(addend) >= (UInt64(1) << (8 * word.bytes)) {
                    throw Failure.invalid
                }
                length += word.bytes
                result.append(.fieldToken(word, field, addend: addend, sliceOffset: sliceOffset))
            }
        }
        guard length <= maxBytes else { throw Failure.invalid }
        return result
    }

    func display(from replies: [Data?]) throws -> Display {
        guard let rule = displayReply else { return output }
        guard replies.indices.contains(rule.step), let reply = replies[rule.step],
              reply.count > max(rule.widthOffset + 1, rule.heightOffset + 1, rule.fpsOffset ?? 0) else {
            throw Failure.unexpectedReply
        }
        func value(at offset: Int) -> Int {
            let pair = [Int(reply[offset]), Int(reply[offset + 1])]
            return rule.bigEndian ? pair[0] * 256 + pair[1] : pair[1] * 256 + pair[0]
        }
        let result = Display(width: value(at: rule.widthOffset), height: value(at: rule.heightOffset),
                             fps: rule.fpsOffset.map { Int(reply[$0]) } ?? output.fps)
        guard result.isSupported else { throw Failure.unexpectedReply }
        return result
    }

    struct Packetizer {
        fileprivate let header: [Token]
        fileprivate let trailer: [Token]
        fileprivate let chunkBytes: Int
        fileprivate let frameLimit: Int

        func send(_ frame: Data, sequence: UInt32, packetSequence: inout UInt32, timestamp: UInt32,
                  keyframe: Bool, write: (Data) throws -> Void) throws {
            guard !frame.isEmpty, frame.count <= frameLimit else { return }
            let count = (frame.count + chunkBytes - 1) / chunkBytes
            var frameCRC: UInt16 = 0xFFFF
            if (header + trailer).contains(where: { if case .fieldToken(_, .frameCRC16Modbus, _, _) = $0 { return true }; return false }) {
                for byte in frame {
                    frameCRC ^= UInt16(byte)
                    for _ in 0..<8 { frameCRC = (frameCRC >> 1) ^ (frameCRC & 1 == 1 ? 0xA001 : 0) }
                }
            }
            for (index, offset) in stride(from: 0, to: frame.count, by: chunkBytes).enumerated() {
                let chunk = frame.dropFirst(offset).prefix(chunkBytes)
                let serial = packetSequence
                packetSequence &+= 1
                let last = index == count - 1
                var packet = Data()
                func value(_ field: Field, _ data: Data, _ sliceOffset: Int) -> UInt32 {
                    switch field {
                    case .frame: return sequence
                    case .packet: return serial
                    case .timestamp: return timestamp
                    case .timestampExtension: return (timestamp & 1023) | 1024
                    case .marker: return last ? 160 : 32
                    case .pictureFlags: return (keyframe ? 1 : 2) | (index == 0 ? 16 : 0) | (last ? 8 : 0)
                    case .offset: return UInt32(offset)
                    case .frameBytes: return UInt32(frame.count)
                    case .chunkBytes: return UInt32(chunk.count)
                    case .chunkIndex: return UInt32(index)
                    case .chunkCount: return UInt32(count)
                    case .sum8: return UInt32(chunk.reduce(UInt8(0), &+))
                    case .packetSum8: return UInt32(data.dropFirst(sliceOffset).reduce(UInt8(0), &+))
                    case .frameCRC16Modbus: return UInt32(frameCRC)
                    case .crc16CCITT:
                        var crc: UInt16 = 0xFFFF
                        for byte in chunk {
                            crc ^= UInt16(byte) << 8
                            for _ in 0..<8 { crc = (crc << 1) ^ ((crc & 0x8000) != 0 ? 0x1021 : 0) }
                        }
                        return UInt32(crc)
                    default: return 0
                    }
                }
                DeclaredJPEGProtocol.append(header, to: &packet, value: value)
                packet.append(chunk)
                DeclaredJPEGProtocol.append(trailer, to: &packet, value: value)
                try write(packet)
            }
        }

        func send(_ frame: Data, sequence: UInt32, write: (Data) throws -> Void) throws {
            var packetSequence = sequence
            try send(frame, sequence: sequence, packetSequence: &packetSequence, timestamp: 0, keyframe: false, write: write)
        }
    }

    func packetizer() throws -> Packetizer {
        try validate()
        let budget = 1472 - chunkBytes
        let trailer = try compile(packetTrailer ?? [], maxBytes: budget)
        let trailerLength = trailer.reduce(0) { count, token in
            switch token {
            case .literal(let data): return count + data.count
            case .fieldToken(let word, _, _, _): return count + word.bytes
            }
        }
        return Packetizer(header: try compile(packetHeader, maxBytes: budget - trailerLength), trailer: trailer,
                          chunkBytes: chunkBytes, frameLimit: frameLimit)
    }
}

/// All socket operations run on the session queue.
final class DeclaredJPEGConnection {
    private let control: TailingSocket?
    private let datagramControl: NinebotUDPSocket?
    private let video: NinebotUDPSocket
    private let rules: DeclaredJPEGProtocol
    private let packetizer: DeclaredJPEGProtocol.Packetizer
    private var nextHeartbeat = Double.infinity
    private var sequence: UInt32 = 0
    private var packetSequence: UInt32 = 0
    private var controlCounter: UInt32 = 0
    private var lastReply: TimeInterval?
    private let origin = ProcessInfo.processInfo.systemUptime
    var canSend: Bool {
        datagramControl == nil || (lastReply.map { ProcessInfo.processInfo.systemUptime - $0 < 4 } ?? false)
    }

    init(local: String, target: String, controlPort: UInt16, videoPort: UInt16,
         rules: DeclaredJPEGProtocol) throws {
        self.rules = rules
        packetizer = try rules.packetizer()
        sequence = rules.initialSequence ?? 0
        let usesUDP = rules.udpControl == true
        control = usesUDP ? nil : try TailingSocket.create()
        datagramControl = usesUDP ? try NinebotUDPSocket(localIP: local, localPort: controlPort,
            remoteIP: target, remotePort: controlPort) : nil
        video = try NinebotUDPSocket(localIP: local, localPort: usesUDP ? videoPort : 0, remoteIP: target, remotePort: videoPort)
        try control?.connect(localIP: local, remoteIP: target, port: controlPort, timeout: 2)
    }

    func start(isActive: () -> Bool) throws -> DeclaredJPEGProtocol.Display {
        var replies: [Data?] = []
        var queued = Data()
        for (index, exchange) in rules.start.enumerated() {
            guard isActive() else { throw CancellationError() }
            if rules.coalesceStartWrites == true, control != nil, index < rules.start.count - 1,
               exchange.reply == nil, (exchange.waitMilliseconds ?? 0) == 0 {
                queued.append(try rules.controlBytes(exchange, counter: controlCounter))
                replies.append(nil)
                continue
            }
            replies.append(try perform(exchange, preceding: queued,
                timeout: Double(rules.startTimeoutMilliseconds ?? 1500) / 1000))
            queued.removeAll()
        }
        if rules.heartbeat != nil {
            nextHeartbeat = ProcessInfo.processInfo.systemUptime
        }
        return try rules.display(from: replies)
    }

    func checkHeartbeat() throws {
        let now = ProcessInfo.processInfo.systemUptime
        if let datagramControl, let reply = rules.heartbeat?.exchange.reply {
            for _ in 0..<8 {
                guard let data = try datagramControl.receive() else { break }
                if try matches(reply, data: data) { lastReply = now }
            }
        }
        if let heartbeat = rules.heartbeat, now >= nextHeartbeat {
            nextHeartbeat = now + Double(heartbeat.intervalMilliseconds) / 1000
            controlCounter &+= 1
            _ = try perform(heartbeat.exchange)
        }
    }

    func send(_ frame: Data, keyframe: Bool = false) throws {
        let currentSequence = sequence
        sequence &+= 1
        let time = UInt32(truncatingIfNeeded: Int64((rules.usesH264
            ? ProcessInfo.processInfo.systemUptime - origin : Date().timeIntervalSince1970) * 1000))
        let copies = keyframe && rules.repeatKeyframe == true ? 2 : 1
        for _ in 0..<copies {
            try packetizer.send(frame, sequence: currentSequence, packetSequence: &packetSequence,
                                timestamp: time, keyframe: keyframe) { try video.send($0, retryOnBackpressure: false) }
        }
    }

    func finish() {
        if let end = rules.end { _ = try? perform(end) }
        control?.close()
        datagramControl?.close()
        video.close()
    }

    private func matches(_ reply: DeclaredJPEGProtocol.Reply, data: Data) throws -> Bool {
        let prefix = try DeclaredJPEGProtocol.bytes(reply.prefixHex)
        let suffix = try DeclaredJPEGProtocol.bytes(reply.suffixHex ?? "")
        guard (reply.minimumBytes == true ? data.count >= reply.bytes : data.count == reply.bytes),
              data.starts(with: prefix), data.suffix(suffix.count) == suffix else { return false }
        if let matches = reply.match {
            for item in matches {
                let expected = try DeclaredJPEGProtocol.bytes(item.hex)
                guard data.count >= item.offset + expected.count,
                      data.dropFirst(item.offset).prefix(expected.count) == expected else { return false }
            }
        }
        if let offset = reply.counterOffset {
            let counter = data.dropFirst(offset).prefix(4).enumerated().reduce(UInt32(0)) {
                $0 | UInt32($1.element) << ($1.offset * 8)
            }
            guard controlCounter &- counter < 4 else { return false }
        }
        return true
    }

    private func perform(_ exchange: DeclaredJPEGProtocol.Exchange, preceding: Data = Data(), timeout: TimeInterval = 1.5) throws -> Data? {
        let outgoing = try preceding + rules.controlBytes(exchange, counter: controlCounter)
        if let datagramControl {
            try datagramControl.send(outgoing)
            return nil
        }
        guard let control else { throw TailingError.closed }
        try control.write(outgoing, timeout: 0.5)
        var response: Data?
        if let reply = exchange.reply {
            if let frame = reply.lengthField {
                let deadline = ProcessInfo.processInfo.systemUptime + timeout
                while response == nil {
                    let remaining = deadline - ProcessInfo.processInfo.systemUptime
                    guard remaining > 0 else { throw DeclaredJPEGProtocol.Failure.unexpectedReply }
                    let head = try control.readExactly(frame.headerBytes, timeout: remaining)
                    let slice = head.dropFirst(frame.offset).prefix(frame.bytes)
                    let rawLength = frame.bigEndian
                        ? slice.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                        : slice.enumerated().reduce(UInt64(0)) { $0 | (UInt64($1.element) << ($1.offset * 8)) }
                    guard rawLength <= 1024 else { throw DeclaredJPEGProtocol.Failure.unexpectedReply }
                    let bodyBytes = Int(rawLength) + (frame.adjustment ?? 0)
                    guard (0...512).contains(bodyBytes), frame.headerBytes + bodyBytes <= 576 else {
                        throw DeclaredJPEGProtocol.Failure.unexpectedReply
                    }
                    let body = bodyBytes > 0 ? try control.readExactly(bodyBytes, timeout: remaining) : Data()
                    let data = head + body
                    if try matches(reply, data: data) { response = data }
                }
            } else {
                let data = try control.readExactly(reply.bytes, timeout: timeout)
                guard try matches(reply, data: data) else { throw DeclaredJPEGProtocol.Failure.unexpectedReply }
                response = data
            }
        }
        if let delay = exchange.waitMilliseconds, delay > 0 {
            Thread.sleep(forTimeInterval: Double(delay) / 1000)
        }
        return response
    }
}
