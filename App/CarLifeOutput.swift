// SPDX-FileCopyrightText: 2026 OpenXPlay.org
// SPDX-License-Identifier: AGPL-3.0-only
// Swift port of OpenXPlay-Stream kotlin/carlife (CarlifeFraming, Proto, CarlifeCrypto, CarlifeInput,
// CarlifeSession, CarlifeOutput, ReceiverProfile). Experimental; see THIRD_PARTY_NOTICES.txt.
import Foundation
import Network
import CryptoKit
import CommonCrypto
import Security
import Darwin

/// Sends the CarPlay picture to a head unit's CarLife app and takes its touches and keys back.
///
/// Wire roles follow the OpenXPlay relay: CarWithin listens on seven TCP ports (one per CarLife
/// channel), announces itself with a one-byte UDP datagram to port 7999, and the head unit
/// connects in. Video is H.264 Annex-B on channel 2. CarLife carries no audio: sound stays on the
/// iPhone and reaches the car over its Bluetooth link.
/// Auto-matrix progress for the home progress bar (1.6.2).
struct MatrixProgress {
    var current: Int          // combo index being tested (0-based)
    var total: Int
    var hit: Bool = false
    var finished: Bool = false // all combos ran, no hit
    var holdRestart: Bool = false
    var skipped: Int = -1 // 1.6.9: combo skipped untested (no first packet), -1 = none
    var etaSeconds: Int = 0
    var percent: Int { total > 0 ? min(100, (current + 1) * 100 / total) : 0 }
    var fraction: Float { total > 0 ? Float(current + 1) / Float(total) : 0 }
}

final class CarLifeOutput {
    static let ports: [UInt16] = [7240, 8240, 9240, 9241, 9242, 9340, 9440]
    static let discoveryPort: UInt16 = 7999

    private let queue = DispatchQueue(label: "CarWithin.carlife", qos: .userInitiated)
    private var listeners: [NWListener] = []
    private var session: CarLifeSession?
    private var generation = UUID()
    private var running = false
    private var targetAddress: String?
    private var videoWidth = 1280, videoHeight = 720, maxFPS = 30
    private var parameters = VideoParameterSets(codec: .h264)
    private var warnedCodec = false
    private var discoverySocket: Int32 = -1
    private var querySocket: Int32 = -1
    private var queryReplies = 0
    private var discoveryErrorLogged = false
    private var timer: DispatchSourceTimer?

    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    /// 1.8.0: first video frame actually sent to the head unit
    /// (after it requested the picture); UI shows 连接成功 once.
    var onConnected: (() -> Void)?
    var onMatrixProgress: ((MatrixProgress) -> Void)?
    /// Every finger the head unit holds, normalized 0…1; an empty list releases them.
    var onTouches: (([TouchPoint]) -> Void)?
    var onControl: ((CarPlayControl) -> Void)?
    var onKeyframeRequest: ((String) -> Void)?

    func start(targetAddress: String?, width: Int, height: Int, fps: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.running = true
            self.targetAddress = targetAddress.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            self.videoWidth = width; self.videoHeight = height; self.maxFPS = max(1, min(60, fps))
            let run = self.generation
            self.listenForDiscoveryQueries()
            for (index, port) in Self.ports.enumerated() { self.listen(port: port, channel: index + 1, run: run) }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 0.2, repeating: 1)
            var ticks = 0
            timer.setEventHandler { [weak self] in
                guard let self, self.generation == run else { return }
                self.receiveDiscoveryQueries()
                self.session?.tick()
                self.checkSession()
                if ticks == 15, self.session == nil {
                    self.log("CarLife: no TCP callback after 15 s; UDP 8999 ready replies: \(self.queryReplies). Verify receiver CarLife mode and hotspot connection.")
                }
                // Announce every 2 s until a head unit has authenticated.
                if ticks % 2 == 0, self.session?.authenticated != true { self.discover() }
                ticks += 1
            }
            timer.resume(); self.timer = timer
            self.state(CWL("CarLife：正在等待车机连接（端口 {1}）", [String(describing: Self.ports[0])]))
        }
    }

    func append(_ accessUnit: Data, codec: VideoCodec) {
        queue.async { [weak self] in self?.appendOnQueue(accessUnit, codec: codec) }
    }

    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }

    // MARK: Listeners

    private func listen(port: UInt16, channel: Int, run: UUID) {
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true; tcp.enableKeepalive = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        guard let endpointPort = NWEndpoint.Port(rawValue: port),
              let listener = try? NWListener(using: parameters, on: endpointPort) else {
            log(CWL("CarLife 端口 {1} 无法监听", [String(describing: port)])); return
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == run else { return }
            if case .failed(let error) = state { self.log(CWL("CarLife 端口 {1} 监听失败：{2}", [String(describing: port), String(describing: error.localizedDescription)])) }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.generation == run else { connection.cancel(); return }
            self.accept(connection, channel: channel)
        }
        listener.start(queue: queue)
        listeners.append(listener)
    }

    private func accept(_ connection: NWConnection, channel: Int) {
        let peer: String
        if case .hostPort(let host, _) = connection.endpoint { peer = "\(host)".split(separator: "%").first.map(String.init) ?? "\(host)" }
        else { peer = CWL("车机") }
        if let existing = session, existing.peer != peer {
            // One head unit at a time.
            connection.cancel(); return
        }
        log("CarLife TCP channel \(channel) connected from \(peer)")
        let link = Link(connection: connection, channel: channel)
        if session == nil || (channel == 1 && session?.ownsChannel(1) == true) {
            // A new control socket always starts a new authenticated lifetime.
            session?.close(reason: CWL("控制连接被替换"))
            parameters = VideoParameterSets(codec: .h264)
            session = makeSession(peer: peer)
        }
        guard let session else { connection.cancel(); return }
        session.attach(link)
        connection.stateUpdateHandler = { [weak self, weak session, weak link] state in
            guard let self, let session, let link else { return }
            switch state {
            case .ready: self.receive(link, session: session)
            case .failed, .cancelled: self.ended(session, link: link, reason: CWL("连接已断开"))
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func makeSession(peer: String) -> CarLifeSession {
        let session = CarLifeSession(peer: peer, width: videoWidth, height: videoHeight, maxFPS: maxFPS)
        session.log = { [weak self] in self?.log("CarLife \($0)") }
        session.onState = { [weak self] in self?.state($0) }
        session.onMatrixProgress = { [weak self] p in DispatchQueue.main.async { self?.onMatrixProgress?(p) } }
        session.onConnected = { [weak self] in DispatchQueue.main.async { self?.onConnected?() } }
        session.onTouches = { [weak self] in self?.onTouches?($0) }
        session.onControl = { [weak self] in self?.onControl?($0) }
        session.scheduleAfter = { [weak self] delay, work in self?.queue.asyncAfter(deadline: .now() + delay) { work() } }
        session.onKeyframeRequest = { [weak self] in self?.onKeyframeRequest?("CarLife：\($0)") }
        return session
    }

    private func receive(_ link: Link, session: CarLifeSession) {
        link.connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self, weak session, weak link] data, _, complete, error in
            guard let self, let session, let link, self.session === session, session.owns(link) else { return }
            if let data { link.buffer.append(data) }
            do {
                while let message = try CarLifeFraming.take(from: &link.buffer, channel: link.channel) {
                    try session.receive(message)
                    guard self.session === session else { return }
                }
            } catch {
                session.close(reason: CWL("协议错误：{1}", [String(describing: error.localizedDescription)]))
                self.ended(session, link: link, reason: nil); return
            }
            if complete || error != nil { self.ended(session, link: link, reason: CWL("车机关闭了连接")); return }
            self.receive(link, session: session)
        }
    }

    private func ended(_ session: CarLifeSession, link: Link, reason: String?) {
        link.connection.cancel()
        guard self.session === session, session.owns(link) || !session.active else { return }
        session.close(reason: reason ?? CWL("会话结束"))
        self.session = nil
        parameters = VideoParameterSets(codec: .h264)
        if running { state(CWL("CarLife：已断开，正在等待车机重新连接")) }
    }

    private func checkSession() {
        guard let session, let failure = session.transportFailure() else { return }
        session.close(reason: failure)
        self.session = nil
        state(CWL("CarLife：{1}，正在等待车机重新连接", [String(describing: failure)]))
    }

    // MARK: Video

    private func appendOnQueue(_ accessUnit: Data, codec: VideoCodec) {
        guard running else { return }
        guard codec == .h264 else {
            if !warnedCodec { warnedCodec = true; log(CWL("CarLife 只支持 H.264，当前 CarPlay 输出 {1}，已忽略画面", [String(describing: codec.displayName)])) }
            return
        }
        guard let units = try? AnnexB.units(in: accessUnit) else { return }
        var picture: [Data] = []
        var keyframe = false
        for unit in units {
            if codec.parameterSet(unit) != nil { _ = parameters.absorb(unit); continue }
            if codec.isRandomAccess(unit) { keyframe = true }
            picture.append(unit)
        }
        guard !picture.isEmpty, let session, parameters.isComplete else { return }
        session.video(picture: picture, keyframe: keyframe, parameterSets: parameters.ordered)
    }

    // MARK: Discovery

    /// One byte to UDP 7999 makes a listening head unit connect back. Broadcast needs the multicast
    /// entitlement on iOS, which a development build may lack, so the local subnet is also swept by
    /// unicast (at most 254 tiny datagrams every 2 s).
    private func discover() {
        if discoverySocket < 0 {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { return }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            discoverySocket = fd
        }
        var targets: [String] = []
        if let targetAddress { targets = [targetAddress] }
        else {
            targets.append("255.255.255.255")
            for network in Self.localNetworks() {
                targets.append(network.broadcast)
                targets.append(contentsOf: network.hosts)
            }
        }
        var failures = 0, lastError: Int32 = 0
        for target in targets {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
            address.sin_port = Self.discoveryPort.bigEndian
            guard inet_pton(AF_INET, target, &address.sin_addr) == 1 else { continue }
            var byte: UInt8 = 1
            let sent = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(discoverySocket, &byte, 1, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if sent < 0 { failures += 1; lastError = errno }
        }
        if failures > 0, !discoveryErrorLogged {
            discoveryErrorLogged = true
            log(CWL("CarLife 发现包有 {1}/{2} 个发送失败（errno {3}）；广播在 iOS 上可能被限制，仍会逐个地址发送。找不到车机时请填写车机 IP", [String(describing: failures), String(describing: targets.count), String(describing: lastError)]))
        }
    }

    // Some receivers query the phone on UDP 8999 instead of reacting to the 7999 beacon.
    // Kept on the session queue so restart/stop cannot race a receive on a reused descriptor.
    private func listenForDiscoveryQueries() {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { log("CarLife UDP 8999 socket failed: \(errno)"); return }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(8999).bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            let failure = errno; close(fd)
            log("CarLife UDP 8999 listen failed: \(failure)"); return
        }
        querySocket = fd
        log("CarLife discovery: UDP 8999 listening; UDP 7999 beacon enabled")
    }

    private func receiveDiscoveryQueries() {
        guard querySocket >= 0 else { return }
        // Bound the work per tick even when another device floods this port.
        for _ in 0..<32 {
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            var bytes = [UInt8](repeating: 0, count: 2048)
            let count = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(querySocket, &bytes, bytes.count, 0, $0, &length)
                }
            }
            guard count >= 0 else { return }
            guard let host = inet_ntoa(address.sin_addr) else { continue }
            let peer = String(cString: host)
            let allowed = targetAddress.map { $0 == peer }
                ?? Self.localNetworks().contains { $0.hosts.contains(peer) }
            guard allowed else { continue }
            let text = String(decoding: bytes.prefix(count), as: UTF8.self)
            guard text.contains("carlifehost") else { continue }
            // Do not bounce ready responses between two phone-side implementations.
            if let json = try? JSONSerialization.jsonObject(with: Data(bytes.prefix(count))) as? [String: Any],
               json["status"] as? String == "ready" { continue }
            let reply = Data("{\"carlifehost\":\"carlife\",\"status\":\"ready\"}".utf8)
            let sent = reply.withUnsafeBytes { data in
                withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(querySocket, data.baseAddress, data.count, 0, $0, length)
                    }
                }
            }
            queryReplies += 1
            if queryReplies == 1 || queryReplies % 30 == 0 {
                log("CarLife discovery query from \(peer):\(UInt16(bigEndian: address.sin_port)); ready reply \(sent == reply.count ? "sent" : "failed")")
            }
        }
    }

    private struct LocalNetwork { let broadcast: String; let hosts: [String] }
    private static func localNetworks() -> [LocalNetwork] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result: [LocalNetwork] = []
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            let name = String(cString: entry.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge"),
                  entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  let mask = entry.pointee.ifa_netmask else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            // Sweep only /24 or smaller networks.
            guard netmask >= 0xFFFF_FF00, netmask != 0xFFFF_FFFF else { continue }
            let network = ip & netmask, broadcast = network | ~netmask
            func text(_ value: UInt32) -> String { "\(value >> 24).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)" }
            let hosts = (network + 1 ..< broadcast).filter { $0 != ip }.map(text)
            result.append(LocalNetwork(broadcast: text(broadcast), hosts: hosts))
        }
        return result
    }

    // MARK: Lifecycle

    private func stopOnQueue() {
        generation = UUID(); running = false
        timer?.cancel(); timer = nil
        listeners.forEach { $0.cancel() }; listeners.removeAll()
        session?.close(reason: CWL("CarPlay 已停止")); session = nil
        parameters = VideoParameterSets(codec: .h264); warnedCodec = false
        if discoverySocket >= 0 { close(discoverySocket); discoverySocket = -1 }
        discoveryErrorLogged = false
        if querySocket >= 0 { close(querySocket); querySocket = -1 }
        queryReplies = 0
    }

    private func log(_ message: String) { onLog?(message) }
    private func state(_ message: String) {
        onLog?(message)
        DispatchQueue.main.async { [weak self] in self?.onState?(message) }
    }

    deinit {
        if discoverySocket >= 0 { close(discoverySocket) }
        if querySocket >= 0 { close(querySocket) }
    }
}

// MARK: - Transport link

/// Transport abstraction: wireless uses one TCP link per channel, wired EA multiplexes
/// every channel over a single stream (see WiredCarLifeOutput).
protocol CarLifeLink: AnyObject {
    var channel: Int { get }
    var pendingBytes: Int { get }
    var stalled: Bool { get }
    func write(_ data: Data)
    func close()
}

final class Link: CarLifeLink {
    let connection: NWConnection
    let channel: Int
    var buffer = Data()
    var pendingBytes = 0
    /// Last time a write completed (or the first write started); detects stalled sockets.
    var progressAt = DispatchTime.now()
    init(connection: NWConnection, channel: Int) { self.connection = connection; self.channel = channel }

    func write(_ data: Data) {
        if pendingBytes == 0 { progressAt = .now() }
        pendingBytes += data.count
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.pendingBytes = max(0, self.pendingBytes - data.count)
            self.progressAt = .now()
            if error != nil { self.connection.cancel() }
        })
    }
    var stalled: Bool { pendingBytes > 0 && DispatchTime.now().uptimeNanoseconds - progressAt.uptimeNanoseconds > 4_000_000_000 }
    func close() { connection.cancel() }
}

// MARK: - Framing

struct CarLifeMessage { let channel: Int; let id: Int; var payload: Data; var stamp: Int = 0 }

enum CarLifeError: LocalizedError {
    case protocolViolation(String)
    var errorDescription: String? { if case .protocolViolation(let code) = self { return code }; return nil }
}

private func require(_ condition: Bool, _ code: String) throws {
    if !condition { throw CarLifeError.protocolViolation(code) }
}

enum CarLifeFraming {
    static let maximumMessageBytes = 67_108_864
    /// Channels 1 (command) and 6 (touch) use 8-byte headers, the rest 12.
    static func headerSize(_ channel: Int) -> Int { channel == 1 || channel == 6 ? 8 : 12 }

    static func encode(_ message: CarLifeMessage) throws -> Data {
        let header = headerSize(message.channel)
        try require(message.payload.count <= maximumMessageBytes - header, "invalid_payload_length")
        var data = Data(capacity: header + message.payload.count)
        if header == 8 {
            try require(message.payload.count <= 65535, "invalid_payload_length")
            data.appendBE(UInt16(message.payload.count)); data.appendBE(UInt16(truncatingIfNeeded: message.stamp))
        } else {
            data.appendBE(UInt32(message.payload.count)); data.appendBE(UInt32(truncatingIfNeeded: message.stamp))
        }
        data.appendBE(UInt32(truncatingIfNeeded: message.id))
        data.append(message.payload)
        return data
    }

    /// Removes one complete message from `buffer`, or returns nil when more bytes are needed.
    static func take(from buffer: inout Data, channel: Int) throws -> CarLifeMessage? {
        let size = headerSize(channel)
        guard buffer.count >= size else { return nil }
        let bytes = [UInt8](buffer.prefix(size))
        let length: Int, id: Int, stamp: Int
        if size == 8 {
            length = Int(bytes[0]) << 8 | Int(bytes[1])
            stamp = Int(bytes[2]) << 8 | Int(bytes[3])
            id = Int(UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7]))
        } else {
            length = Int(UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))
            stamp = Int(UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7]))
            id = Int(UInt32(bytes[8]) << 24 | UInt32(bytes[9]) << 16 | UInt32(bytes[10]) << 8 | UInt32(bytes[11]))
        }
        try require((0...(maximumMessageBytes - size)).contains(length), "invalid_payload_length")
        // Bounded input: only the video channel carries large messages, and it is outbound.
        try require(length <= 4 * 1024 * 1024, "payload_too_large")
        guard buffer.count >= size + length else { return nil }
        let payload = Data(buffer[(buffer.startIndex + size)..<(buffer.startIndex + size + length)])
        buffer.removeFirst(size + length)
        return CarLifeMessage(channel: channel, id: id, payload: payload, stamp: stamp)
    }
}

private extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) { Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) } }
}

// MARK: - Protobuf subset

/// Presence-aware subset of proto2; unknown fields are skipped, never interpreted.
struct CarLifeProto {
    private(set) var integers: [Int: Int64] = [:]
    private(set) var strings: [Int: [Data]] = [:]
    func number(_ field: Int) -> Int64? { integers[field] }
    func text(_ field: Int) -> String? { strings[field]?.last.map { String(decoding: $0, as: UTF8.self) } }
    func messages(_ field: Int) -> [CarLifeProto] { (strings[field] ?? []).compactMap { try? CarLifeProto(parsing: $0) } }

    init(parsing data: Data) throws {
        let bytes = [UInt8](data)
        var offset = 0
        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for index in 0..<10 {
                try require(offset < bytes.count, "malformed_protobuf")
                let next = bytes[offset]; offset += 1
                if index == 9 { try require(next <= 1, "malformed_protobuf") }
                value |= UInt64(next & 127) << UInt64(index * 7)
                if next < 128 { return value }
            }
            throw CarLifeError.protocolViolation("malformed_protobuf")
        }
        func skip(_ count: Int) throws {
            try require(count >= 0 && count <= bytes.count - offset, "malformed_protobuf"); offset += count
        }
        func field(_ tag: UInt64, depth: Int, collect: Bool) throws {
            try require(depth < 32 && (1...536_870_911).contains(tag >> 3), "malformed_protobuf")
            let number = Int(tag >> 3)
            switch tag & 7 {
            case 0: let value = try varint(); if collect { integers[number] = Int64(bitPattern: value) }
            case 1: try skip(8)
            case 2:
                let length = try varint()
                try require(length <= UInt64(bytes.count - offset), "malformed_protobuf")
                let end = offset + Int(length)
                if collect { strings[number, default: []].append(Data(bytes[offset..<end])) }
                offset = end
            case 3:
                while true {
                    let nested = try varint()
                    if nested & 7 == 4 { try require(nested >> 3 == UInt64(number), "malformed_protobuf"); break }
                    try field(nested, depth: depth + 1, collect: false)
                }
            case 5: try skip(4)
            default: throw CarLifeError.protocolViolation("malformed_protobuf")
            }
        }
        while offset < bytes.count { try field(try varint(), depth: 0, collect: true) }
    }
}

struct CarLifeProtoWriter {
    private(set) var data = Data()
    private mutating func varint(_ number: UInt64) {
        var value = number
        while value & ~UInt64(127) != 0 { data.append(UInt8(value & 127) | 128); value >>= 7 }
        data.append(UInt8(value))
    }
    func number(_ field: Int, _ value: Int64) -> Self {
        var copy = self; copy.varint(UInt64(field) << 3); copy.varint(UInt64(bitPattern: value)); return copy
    }
    func text(_ field: Int, _ value: String) -> Self { bytes(field, Data(value.utf8)) }
    func bytes(_ field: Int, _ value: Data) -> Self {
        var copy = self; copy.varint(UInt64(field) << 3 | 2); copy.varint(UInt64(value.count)); copy.data.append(value); return copy
    }
}

// MARK: - Crypto

private final class CarLifeCrypto {
    private var key: Data?
    private(set) var active = false

    /// RSA-PKCS#1 encrypts a fresh AES-128 key with the head unit's SubjectPublicKeyInfo.
    func negotiate(publicKey base64: String) throws -> String {
        guard let der = Data(base64Encoded: base64) else { throw CarLifeError.protocolViolation("invalid_public_key") }
        let pkcs1 = Self.rsaKey(fromSPKI: der) ?? der
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        guard let publicKey = SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, nil) else {
            throw CarLifeError.protocolViolation("invalid_public_key")
        }
        var fresh = Data(count: 16)
        let status = fresh.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        try require(status == errSecSuccess, "random_failed")
        guard let encrypted = SecKeyCreateEncryptedData(publicKey, .rsaEncryptionPKCS1, fresh as CFData, nil) as Data? else {
            throw CarLifeError.protocolViolation("content_encryption_failed")
        }
        key = fresh
        return encrypted.base64EncodedString()
    }

    func activate() throws { try require(key != nil, "unexpected_phase"); active = true }

    func transform(_ message: CarLifeMessage, encrypt: Bool) throws -> CarLifeMessage {
        guard active, message.id != 98305, !message.payload.isEmpty, let key else { return message }
        var output = Data(count: message.payload.count + kCCBlockSizeAES128)
        let outputCount = output.count
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            message.payload.withUnsafeBytes { input in
                key.withUnsafeBytes { k in
                    CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                            k.baseAddress, kCCKeySizeAES128, nil,
                            input.baseAddress, message.payload.count, out.baseAddress, outputCount, &moved)
                }
            }
        }
        try require(status == kCCSuccess, "content_encryption_failed")
        output.count = moved
        var result = message; result.payload = output
        return result
    }

    /// MD5 over "CARLIFE" + brand + model + sdk + the challenge after its "2.0;" prefix.
    static func authenticate(brand: String, model: String, sdk: String, challenge: String) throws -> String {
        try require(challenge.hasPrefix("2.0;") && challenge.count > 4, "unsupported_auth_challenge")
        let text = "CARLIFE" + brand + model + sdk + challenge.dropFirst(4)
        return Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// SubjectPublicKeyInfo → PKCS#1 RSAPublicKey (the BIT STRING contents), as SecKey expects.
    private static func rsaKey(fromSPKI der: Data) -> Data? {
        let bytes = [UInt8](der)
        func tlv(_ at: Int) -> (tag: UInt8, start: Int, end: Int)? {
            guard at + 1 < bytes.count else { return nil }
            var length = Int(bytes[at + 1]), start = at + 2
            if length & 0x80 != 0 {
                let count = length & 0x7f
                guard count > 0, count <= 4, start + count <= bytes.count else { return nil }
                length = bytes[start..<(start + count)].reduce(0) { $0 << 8 | Int($1) }
                start += count
            }
            guard start + length <= bytes.count else { return nil }
            return (bytes[at], start, start + length)
        }
        guard let outer = tlv(0), outer.tag == 0x30,
              let algorithm = tlv(outer.start), algorithm.tag == 0x30,
              let bits = tlv(algorithm.end), bits.tag == 0x03, bits.end > bits.start + 1, bytes[bits.start] == 0 else { return nil }
        return Data(bytes[(bits.start + 1)..<bits.end])
    }
}

// MARK: - Session

/// One head unit and one authenticated lifetime; a reconnect always gets a new instance.
/// Confined to the CarLifeOutput queue.
final class CarLifeSession {
    /// 3.x receivers (protocol 1) neither challenge nor accept parameter sets on every keyframe.
    private enum Profile { case legacy, current
        init?(major: Int64) { switch major { case 1, 2: self = .legacy; case 3, 4: self = .current; default: return nil } }
    }
    // Device information the auth hash is computed over; kept equal to the OpenXPlay relay.
    private static let brand = "OpenXPlay", model = "Relay", sdk = "1"

    let peer: String
    private(set) var active = true
    private(set) var authenticated = false
    private var channels: [Int: CarLifeLink] = [:]
    private let crypto = CarLifeCrypto()
    private var profile: Profile?
    private var deviceSent = false, authAnswered = false, authAccepted = false
    private var versionAt: DispatchTime?
    private var streaming = false
    private var encryptionRequested = false
    private let width: Int, height: Int, maxFPS: Int
    private var fps: Int
    private var encoderChannel = 1
    private var lastSent = DispatchTime.now()
    private var lastKeyframeRequest = DispatchTime(uptimeNanoseconds: 0)
    private let createdAt = DispatchTime.now()
    private var framesSent = 0
    /// Latest keyframe seen before the head unit asks for video; flushed on
    /// 98313 so the first picture does not wait for the next IDR.
    private var cachedKeyframe: (picture: [Data], parameterSets: [Data])?
    private var waitingForKeyframe = true
    private var parameterSetsSent = false
    private var skips = 0
    /// Held fingers in the order they went down; pointer-up indexes refer to this order.
    private var touches: [TouchPoint] = []
    /// Above this backlog on the video socket, frames are skipped to the next keyframe.
    private let skipPendingBytes = 1024 * 1024

    var log: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onConnected: (() -> Void)?
    var onMatrixProgress: ((MatrixProgress) -> Void)?
    var onTouches: (([TouchPoint]) -> Void)?
    var onControl: ((CarPlayControl) -> Void)?
    var onKeyframeRequest: ((String) -> Void)?
    /// Owner-queue delayed execution (session is queue-confined); set by both owners.
    var scheduleAfter: ((TimeInterval, @escaping () -> Void) -> Void)?
    // 1.5.4 auto-matrix: combo index within this session, -1 = not started.
    private var matrixIndex = -1
    private var matrixHit = false
    private var effectiveMDFull: Bool?
    // 1.6.2 matrix-external factors (nil = manual switch value).
    private var effectiveModuleTiming: Int?
    private var effectiveMDVersion: Int?
    private var effectiveEarlyExtras: Int?
    // 1.6.3 front groups: B module-status 1 s periodic, C reopen EA on
    // first 98305 then handshake on the fresh session.
    private var effectiveModulePeriodic: Bool?
    // 1.6.4 OpenXPlay-benchmark front groups A/E (in-session factors).
    private var effectiveOXOrder: Bool?
    private var effectiveOXTrigger: Bool?
    private var oxTick65642Sent = false
    private var oxTick65611Sent = false
    private var oxOrderOn: Bool { effectiveOXOrder ?? UserDefaults.standard.bool(forKey: "duylDiagOXOrder") }
    private var oxTriggerOn: Bool { effectiveOXTrigger ?? UserDefaults.standard.bool(forKey: "duylDiagOXTrigger") }
    // 1.6.4 F/G/H (unknown3): video bootstrap placeholder pre-MATCH,
    // heartbeat cadence 0=1s/1=5s/2=off, whole-session rebuild after
    // repeated 98305 without progress.
    private var effectiveVideoBootstrap: Bool?
    private var effectiveHeartbeatMode: Int?
    private var effectiveRebuildSession: Bool?
    // 1.7.0 Baidu transplant (baidu-carlife-ipa.md): inner-header 2nd
    // field is type, not stamp. Modes: 1 full (MATCH type2 -> MD type3,
    // no FG/SCREEN, MODULE +500ms type3, single-buffer write),
    // 2 same without MODULE, 3 MATCH type2 only, 4 all type3,
    // 5 type2/3 with old batch order, 6 old stamp=0 baseline.
    private var effectiveBaiduMode: Int?
    private var baiduMode: Int { effectiveBaiduMode ?? UserDefaults.standard.integer(forKey: "duylDiagBaiduMode") }
    // 1.7.1 (after-hit.md): 98307/98343 fallback FG+MODULE once per
    // handshake round; heartbeat start logged once (per-frame exempt).
    private var huInfoFallbackSent = false
    // 1.7.2 (v171-log.md): statistic chain + DATA_SUBSCRIBE answer,
    // once per handshake round (anti-amplification).
    private var statisticChainSent = false
    private var dataSubscribeAnswered = false
    private var heartbeatLogged = false
    private var lastHeartbeatAt: DispatchTime?
    private var rebuildRepeatCount = 0
    private var videoBootstrapOn: Bool { effectiveVideoBootstrap ?? UserDefaults.standard.bool(forKey: "duylDiagVideoBootstrap") }
    private var heartbeatMode: Int { effectiveHeartbeatMode ?? UserDefaults.standard.integer(forKey: "duylDiagHeartbeatMode") }
    var onReopenEARequest: (() -> Void)?
    var onRebuildSessionRequest: (() -> Void)?
    // 1.5.5 timing diagnostics: framing is byte-identical to Crelay, so the
    // remaining suspects are timing/queueing. streamReady = first CarPlay
    // video frame seen; pendingHandshake defers MATCH until then.
    private var streamReady = false
    private var pendingHandshake: (() -> Void)?
    private var pendingWaits = 0
    private var matrixIdempotentRepeats = 0
    // 1.6.0 combo A: single MATCH then absolute silence; repeats ignored
    // until this deadline so the HU gets a full 15 s window.
    private var matrixSilenceUntil: DispatchTime?
    private var matrixSilenceRepeats = 0
    private var matrixHoldSession = false
    private var matrixStartedAt: DispatchTime?
    private var matrixStartIndex = 0
    /// Emit home progress: current/total, ETA from measured per-combo pace
    /// (nominal 3.5 s/combo before the first combo completes).
    private func emitMatrixProgress(hit: Bool = false, finished: Bool = false, holdRestart: Bool = false) {
        let total = Self.matrixCombos.count
        let current = min(max(matrixIndex, 0), total - 1)
        let remaining = max(0, total - 1 - current)
        var eta = Int(Double(remaining) * 3.5)
        if let started = matrixStartedAt {
            let done = current - matrixStartIndex
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
            if done > 0 { eta = Int(elapsed / Double(done) * Double(remaining)) }
        }
        onMatrixProgress?(MatrixProgress(current: current, total: total, hit: hit,
                                         finished: finished, holdRestart: holdRestart, etaSeconds: eta))
    }

    init(peer: String, width: Int, height: Int, maxFPS: Int) {
        self.peer = peer; self.width = width; self.height = height; self.maxFPS = maxFPS; fps = maxFPS
    }

    func attach(_ link: CarLifeLink) {
        channels.updateValue(link, forKey: link.channel)?.close()
        if link.channel == 1 { log?(CWL("车机 {1} 已连接", [String(describing: peer)])) }
    }
    func owns(_ link: CarLifeLink) -> Bool { channels[link.channel] === link }
    func ownsChannel(_ channel: Int) -> Bool { channels[channel] != nil }

    func receive(_ wire: CarLifeMessage) throws {
        guard active else { return }
        let message = try crypto.transform(wire, encrypt: false)
        guard profile != nil || message.id == 98305 else {
            // 1.6.2: OpenXPlay handles message/statistics.before_version;
            // log (never silently drop) so a car log shows pre-version ids.
            log?(CWL("版本帧前收到命令 ch{1} id={2} len={3}（未应答，待确证）",
                     [String(message.channel), String(message.id), String(message.payload.count)]))
            return
        }
        if matrixIndex >= 0, !matrixHit, message.id != 98305 {
            matrixHit = true
            emitMatrixProgress(hit: true)
            log?(CWL("★★★ 自动矩阵命中组合 #{1}：车机发新命令 id={2}，停发98305/推进握手 ★★★", [String(matrixIndex), String(message.id)]))
        }
        func proto() throws -> CarLifeProto { try CarLifeProto(parsing: message.payload) }
        switch message.id {
        case 98305:
            // Head units re-send the version frame (OpenXPlay has a dedicated
            // idempotent_eap_version path); re-answer without resetting state
            // instead of tearing the EA session down into a reconnect loop.
            if profile != nil {
                if pendingHandshake != nil {
                    pendingWaits += 1
                    log?(CWL("等CarPlay推流中，车机重发98305第{1}次，暂不答MATCH", [String(pendingWaits)]))
                    if !(UserDefaults.standard.bool(forKey: "duylDiagAutoMatrix") && pendingWaits >= 3) { break }
                    pendingHandshake = nil; pendingWaits = 0
                }
                if UserDefaults.standard.bool(forKey: "duylDiagAutoMatrix"), !matrixHit {
                    if matrixHoldSession { break }
                    let cur = matrixIndex >= 0 && matrixIndex < Self.matrixCombos.count ? Self.matrixCombos[matrixIndex] : nil
                    if let cur, cur.14, let until = matrixSilenceUntil, DispatchTime.now() < until {
                        matrixSilenceRepeats += 1
                        log?(CWL("自动矩阵组合 #{1} 长静默中，车机重发98305第{2}次，绝对静默不答", [String(matrixIndex), String(matrixSilenceRepeats)]))
                        break
                    }
                    if let cur, cur.9, matrixIdempotentRepeats < 3 {
                        matrixIdempotentRepeats += 1
                        let m = cur.0 ? CarLifeProtoWriter().number(1, 1).number(2, 2).data
                                      : CarLifeProtoWriter().number(1, 1).data
                        send(1, 65538, m, stamp: cur.1 ? message.stamp : 0)
                        log?(CWL("自动矩阵组合 #{1} 幂等重答MATCH（第{2}次）", [String(matrixIndex), String(matrixIdempotentRepeats)]))
                        break
                    }
                    // 1.6.4 H: repeats without progress -> whole-session
                    // rebuild once, resume this combo on the fresh session.
                    if let cur, cur.35 == 1,
                       UserDefaults.standard.integer(forKey: "duylDiagRebuildDoneCombo") != matrixIndex {
                        rebuildRepeatCount += 1
                        if rebuildRepeatCount < 3 {
                            log?(CWL("自动矩阵组合 #{1} 整会话重建实验：车机重发98305第{2}次未推进", [String(matrixIndex), String(rebuildRepeatCount)]))
                            break
                        }
                        rebuildRepeatCount = 0
                        UserDefaults.standard.set(matrixIndex, forKey: "duylDiagRebuildDoneCombo")
                        UserDefaults.standard.set(matrixIndex, forKey: "duylDiagMatrixResumeIndex")
                        log?(CWL("自动矩阵组合 #{1} 重发3次未推进，整会话重建再握手", [String(matrixIndex)]))
                        onRebuildSessionRequest?()
                        break
                    }
                    matrixIdempotentRepeats = 0
                    matrixSilenceUntil = nil; matrixSilenceRepeats = 0
                    // 1.5.4: HU still re-sending => previous combo failed;
                    // rotate to next combo and re-send handshake in-session.
                    matrixIndex += 1
                    if matrixIndex >= Self.matrixCombos.count {
                        // 1.6.9: resume index now tracks the running combo;
                        // clear it when the matrix finishes so a fresh
                        // start begins at #0 again.
                        UserDefaults.standard.removeObject(forKey: "duylDiagMatrixResumeIndex")
                        log?(CWL("自动矩阵 {1} 组全部跑完仍未命中", [String(Self.matrixCombos.count)]))
                        matrixHit = true; emitMatrixProgress(finished: true); break
                    }
                    deviceSent = false
                    sendMatrixCombo(stamp: message.stamp)
                    break
                }
                let major = (try? proto())?.number(1) ?? 0
                if UserDefaults.standard.bool(forKey: "duylDiagRebuildSession"),
                   !UserDefaults.standard.bool(forKey: "duylDiagRebuildDoneManual"), !matrixHit {
                    rebuildRepeatCount += 1
                    if rebuildRepeatCount >= 3 {
                        rebuildRepeatCount = 0
                        UserDefaults.standard.set(true, forKey: "duylDiagRebuildDoneManual")
                        log?(CWL("诊断H：重发98305达3次未推进，整会话重建再握手"))
                        onRebuildSessionRequest?()
                    } else {
                        log?(CWL("诊断H：车机重发98305第{1}次未推进", [String(rebuildRepeatCount)]))
                    }
                } else if (1...5).contains(baiduMode) || matrixHit
                            || UserDefaults.standard.bool(forKey: "duylDiagIdempotentMatch") {
                    // 1.7.1 (after-hit.md #5): HU timed out and re-sent
                    // 98305; idempotently re-answer the full batch
                    // MATCH+MD_INFO+FOREGROUND (OpenXPlay
                    // idempotent_eap_version), resetting deviceSent,
                    // heartbeat timing and the 98307 fallback, instead
                    // of ignoring it into a dead loop.
                    deviceSent = false
                    huInfoFallbackSent = false
                    statisticChainSent = false; dataSubscribeAnswered = false
                    streaming = false; waitingForKeyframe = true
                    lastHeartbeatAt = nil
                    let d = UserDefaults.standard
                    let m = d.bool(forKey: "duylDiagMatchDouble")
                        ? CarLifeProtoWriter().number(1, 1).number(2, 2).data
                        : CarLifeProtoWriter().number(1, 1).data
                    log?(CWL("车机重复发送协议版本 {1}，幂等重答全批 MATCH+MD_INFO+FOREGROUND", [String(describing: major)]))
                    sendBatch(match: m, stamp: d.bool(forKey: "duylDiagStampEcho") ? message.stamp : 0,
                              order: 0, paced: false)
                } else {
                    log?(CWL("车机重复发送协议版本 {1}，忽略不重发 MATCH", [String(describing: major)]))
                }
                break
            }
            let payload = try proto()
            // Settings: 0 auto (follow HU declaration), 1 MyLife 4.x (auth
            // challenge flow), 2 MyLife 3.x (no auth). Civic declares 2.0
            // yet OpenXPlay treats it via 4.x settings, so allow forcing.
            let mode = UserDefaults.standard.integer(forKey: "duylCarLifeProtocolMode")
            let declared = payload.number(1) ?? 0
            let major: Int64 = mode == 1 ? 4 : mode == 2 ? 3 : declared
            guard let selected = Profile(major: major) else {
                log?(CWL("车机协议版本不受支持（{1}）", [String(describing: payload.number(1).map(String.init) ?? CWL("无"))]))
                throw CarLifeError.protocolViolation("version_mismatch")
            }
            profile = selected; versionAt = .now()
            log?(CWL("协议版本 车机声明 {1}.{2}，生效 {3}（{4}）", [String(describing: declared), String(describing: payload.number(2) ?? 0), String(describing: major), String(describing: selected == .legacy ? CWL("3.x 不认证") : CWL("4.x 认证"))]))
            // A/B step 2 (1.5.1): timing batch alone did not advance the
            // Civic HU (still re-sends 98305 every 3 s), so MATCH is now the
            // spec single field matchStatus=1 (08 01). Stamp is logged, not
            // echoed, to keep one variable per step. Batch order unchanged:
            // MATCH+FOREGROUND+SCREEN_ON+MD_INFO, MODULE_STATUS +500 ms.
            log?(CWL("车机版本帧 stamp=0x{1}", [String(message.stamp, radix: 16)]))
            // 1.6.3 C: first 98305 -> reopen EA session, handshake on the
            // fresh session (resume index preserved, once per combo).
            if onReopenEARequest != nil {
                let dflt = UserDefaults.standard
                if d_matrixOn() {
                    let idx = min(max(0, dflt.integer(forKey: "duylDiagMatrixResumeIndex")), Self.matrixCombos.count - 1)
                    if Self.matrixCombos[idx].26 == 1, dflt.integer(forKey: "duylDiagReopenEADoneCombo") != idx {
                        dflt.set(idx, forKey: "duylDiagReopenEADoneCombo")
                        dflt.set(idx, forKey: "duylDiagMatrixResumeIndex")
                        log?(CWL("自动矩阵组合 #{1} 首收98305后重开EA会话再握手", [String(idx)]))
                        onReopenEARequest?()
                        break
                    }
                } else if dflt.bool(forKey: "duylDiagReopenEA"), !dflt.bool(forKey: "duylDiagReopenEADoneManual") {
                    dflt.set(true, forKey: "duylDiagReopenEADoneManual")
                    log?(CWL("诊断：首收98305后重开EA会话再握手"))
                    onReopenEARequest?()
                    break
                }
            }
            if d_matrixOn() {
                matrixIndex = min(max(0, UserDefaults.standard.integer(forKey: "duylDiagMatrixResumeIndex")), Self.matrixCombos.count - 1)
                matrixHit = false; matrixHoldSession = false
                matrixStartedAt = DispatchTime.now(); matrixStartIndex = matrixIndex
                if matrixIndex > 0 { log?(CWL("自动矩阵从组合 #{1} 继续（实验组重启续跑）", [String(matrixIndex)])) }
                sendMatrixCombo(stamp: message.stamp)
                onState?(CWL("CarLife：自动矩阵测试中（共 {1} 组）", [String(Self.matrixCombos.count)]))
                break
            }
            // 1.5.2 diagnostic toggles (default off = 1.5.1 behaviour), one
            // install tests all variants in-car.
            let d = UserDefaults.standard
            let stampEcho = d.bool(forKey: "duylDiagStampEcho")
            let mdFull = d.bool(forKey: "duylDiagMDInfoFull")
            let order = d.integer(forKey: "duylDiagOrderVariant") // 0 default 1 MD early 2 MD late
            let matchDouble = d.bool(forKey: "duylDiagMatchDouble")
            let matchOnly = d.bool(forKey: "duylDiagMatchOnly")
            let waitStream = d.bool(forKey: "duylDiagWaitStream")
            let paced = d.bool(forKey: "duylDiagPacedSend")
            let idempotent = d.bool(forKey: "duylDiagIdempotentMatch")
            let split = d.bool(forKey: "duylDiagSplitWrite")
            let noOuter = d.bool(forKey: "duylDiagNoOuter")
            let outerPlus8 = d.bool(forKey: "duylDiagOuterLenPlus8")
            let inner12 = d.bool(forKey: "duylDiagInner12")
            let btId = d.bool(forKey: "duylDiagBluetoothIdentity")
            let eaTiming = d.integer(forKey: "duylDiagEATiming")
            let publishMode = d.integer(forKey: "duylDiagPublishMode")
            let runLoopCommon = d.bool(forKey: "duylDiagRunLoopCommon")
            let preHandshake = d.integer(forKey: "duylDiagPreHandshake")
            let moduleTiming = d.integer(forKey: "duylDiagModuleTiming")
            let mdVersion = d.integer(forKey: "duylDiagMDVersion")
            let earlyExtras = d.integer(forKey: "duylDiagEarlyExtras")
            let btPeripheral = d.bool(forKey: "duylDiagBTPeripheral")
            let modulePeriodic = d.bool(forKey: "duylDiagModulePeriodic")
            let reopenEA = d.bool(forKey: "duylDiagReopenEA")
            let preAfterOpen = d.bool(forKey: "duylDiagPreAfterOpen")
            let oxOrder = d.bool(forKey: "duylDiagOXOrder")
            let oxIdent = d.bool(forKey: "duylDiagOXIdent")
            let oxMainLoop = d.bool(forKey: "duylDiagOXMainLoop")
            let oxPlugin = d.bool(forKey: "duylDiagOXPlugin")
            let oxTrigger = d.bool(forKey: "duylDiagOXTrigger")
            let videoBootstrap = d.bool(forKey: "duylDiagVideoBootstrap")
            let heartbeatMode = d.integer(forKey: "duylDiagHeartbeatMode")
            let rebuildSession = d.bool(forKey: "duylDiagRebuildSession")
            let dualOuter = d.bool(forKey: "duylDiagDualOuter")
            log?(CWL("诊断开关 stamp回显={1} MD补字段={2} 顺序={3} MATCH双字段={4} MATCH单帧={5} 等推流={6} 节奏发送={7} 幂等重答={8}",
                     [stampEcho ? "开" : "关", mdFull ? "开" : "关", String(order), matchDouble ? "开" : "关", matchOnly ? "开" : "关",
                      waitStream ? "开" : "关", paced ? "开" : "关", idempotent ? "开" : "关"]) +
                 " 蓝牙身份=\(btId) EA时机=\(eaTiming) publish=\(publishMode) RunLoopCommon=\(runLoopCommon) 握手前预发=\(preHandshake) 模块时机=\(moduleTiming) MD版本字段=\(mdVersion) 早期附加=\(earlyExtras) 蓝牙外设后台=\(btPeripheral) 模块周期=\(modulePeriodic) 重开EA=\(reopenEA) 预发流open后=\(preAfterOpen) OX原序=\(oxOrder) OX识别整表=\(oxIdent) OX主循环调度=\(oxMainLoop) OX端点插件=\(oxPlugin) OX触发兜底=\(oxTrigger) 视频占位前置=\(videoBootstrap) 心跳节奏=\(heartbeatMode) 整会话重建=\(rebuildSession) 双外帧=\(dualOuter) 分写=\(split ? "开" : "关") 裸内帧=\(noOuter ? "开" : "关") 长度含自身=\(outerPlus8 ? "开" : "关") 内头12B=\(inner12 ? "开" : "关")")
            if waitStream, !streamReady {
                let stamp = message.stamp
                pendingWaits = 0
                pendingHandshake = { [weak self] in self?.sendManualHandshake(stamp: stamp) }
                log?(CWL("等CarPlay推流后再答MATCH（推流未到，握手已挂起）"))
                onState?(CWL("CarLife：等CarPlay推流后握手"))
                break
            }
            sendManualHandshake(stamp: message.stamp)
        case 98307:
            // 1.7.1 (after-hit.md #3/#4): log payload hex, move legacy
            // established forward, FG+MODULE fallback once.
            log?(CWL("收 {1} len={2} payload={3}", [String(message.id), String(message.payload.count),
                     message.payload.map { String(format: "%02x", $0) }.joined()]))
            if !authenticated, profile == .legacy { established(reason: CWL("车机HU_INFO到达")) }
            if UserDefaults.standard.bool(forKey: "duylDiagMatchOnly") {
                log?(CWL("E2 MATCH单帧实验中，忽略 {1} 不发 MD_INFO", [String(message.id)]))
            } else {
                sendDevice()
                if !huInfoFallbackSent {
                    huInfoFallbackSent = true
                    send(1, 65563)
                    if let scheduleAfter { scheduleAfter(0.5) { [weak self] in self?.sendModuleStatus(force: true) } }
                    else { sendModuleStatus(force: true) }
                    log?(CWL("98307 兜底重发 FOREGROUND+MODULE 一次"))
                }
            }
        case 98343, 98344, 98316, 98345:
            // 1.7.2 statistic chain default (v171-log.md): Baidu
            // onHandleStatisticMessage packs MD_AUTHEN_RESULT
            // 65611 (type2, result=1) then HU_CONFIG_REQUEST
            // 65617 (type1, empty); CAR_DATA_SUBSCRIBE 65585
            // (type3, empty) follows. Once per round; the old
            // experiment-E resume batch re-sent MD+FG every round
            // and amplified HU_INFO/statistics repeats x12.
            log?(CWL("收统计 {1} len={2} payload={3}", [String(message.id), String(message.payload.count),
                     message.payload.map { String(format: "%02x", $0) }.joined()]))
            if !authenticated, profile == .legacy { established(reason: CWL("车机统计到达")) }
            if !statisticChainSent {
                statisticChainSent = true
                send(1, 65611, CarLifeProtoWriter().number(1, 1).data)
                send(1, 65617)
                send(1, 65585)
                log?(CWL("统计链默认：65611+65617空载荷+65585空载荷（本轮一次）"))
            } else {
                log?(CWL("统计链本轮已发，忽略重复 {1} 不放大", [String(message.id)]))
            }
        case 98371:
            // 1.7.2 DATA_SUBSCRIBE (0x18043) answer 65604
            // (0x10044), empty payload. Evidence: Baidu
            // packSimpleDataMessage writes type3 empty; Crelay
            // id-class map 0x10044->3; OpenXPlay type table gives
            // 0 (conflict noted in v172-notes.md, type3 chosen).
            log?(CWL("收 DATA_SUBSCRIBE 98371 len={1} payload={2}", [String(message.payload.count),
                     message.payload.map { String(format: "%02x", $0) }.joined()]))
            if !dataSubscribeAnswered {
                dataSubscribeAnswered = true
                send(1, 65604)
                log?(CWL("DATA_SUBSCRIBE 应答 65604 空载荷 type3（本轮一次）"))
            }
        case 98376:
            try require(deviceSent, "unexpected_phase")
            guard let challenge = try proto().text(1) else { throw CarLifeError.protocolViolation("malformed_protobuf") }
            let answer = try CarLifeCrypto.authenticate(brand: Self.brand, model: Self.model, sdk: Self.sdk, challenge: challenge)
            send(1, 65609, CarLifeProtoWriter().text(1, answer).data)
            authAnswered = true
        case 98378:
            try require(authAnswered, "unexpected_phase")
            try require(try proto().number(1) == 1, "auth_rejected")
            authAccepted = true
            send(1, 65611, CarLifeProtoWriter().number(1, 1).data)
        case 98380:
            try require(authAccepted, "unexpected_phase")
            established(reason: CWL("认证通过"))
            let flags: [(String, Int64)] = [("AAC_SUPPORT", 0), ("CONTENT_ENCRYPTION", 0), ("CONNECT_TYPE", 5)]
            var writer = CarLifeProtoWriter().number(1, Int64(flags.count))
            for (key, value) in flags { writer = writer.bytes(2, CarLifeProtoWriter().text(1, key).number(2, value).data) }
            if oxTriggerOn { send(1, 65617); log?(CWL("实验E：feature_config 空载荷")) }
            else { send(1, 65617, writer.data) }
        case 98386:
            let wantsEncryption = try proto().messages(2).contains { $0.text(1) == "CONTENT_ENCRYPTION" && $0.number(2) == 1 }
            if wantsEncryption, !encryptionRequested, !crypto.active {
                encryptionRequested = true
                log?(CWL("车机要求内容加密"))
                send(1, 65642)
            }
        case 98411:
            try require(authenticated && !crypto.active, "unexpected_phase")
            guard let key = try proto().text(1) else { throw CarLifeError.protocolViolation("malformed_protobuf") }
            send(1, 65644, CarLifeProtoWriter().text(1, try crypto.negotiate(publicKey: key)).data)
        case 98413:
            try require(!crypto.active, "unexpected_phase")
            send(1, 65646)
        case 98415:
            try crypto.activate()
            log?(CWL("内容加密已启用"))
        case 98311:
            // A receiver that does not challenge establishes the session at video negotiation.
            if !authenticated, profile == .legacy { established(reason: CWL("车机无需认证")) }
            try require(authenticated, "unexpected_phase")
            let payload = try proto()
            guard let rawWidth = payload.number(1), let rawHeight = payload.number(2),
                  (16...16384).contains(rawWidth), (16...16384).contains(rawHeight) else {
                throw CarLifeError.protocolViolation("invalid_display")
            }
            let requestedFPS = Int(payload.number(3) ?? 0)
            fps = requestedFPS > 0 ? min(max(requestedFPS, 1), maxFPS) : maxFPS
            encoderChannel = message.channel
            log?(CWL("车机屏幕 {1}×{2}，请求 {3} FPS；发送 {4}×{5} @ {6} FPS H.264", [String(describing: rawWidth), String(describing: rawHeight), String(describing: requestedFPS), String(describing: width), String(describing: height), String(describing: fps)]))
            send(encoderChannel, 65544, CarLifeProtoWriter().number(1, Int64(width)).number(2, Int64(height)).number(3, Int64(fps)).data)
        case 98313:
            try require(authenticated, "unexpected_phase")
            streaming = true; waitingForKeyframe = true
            onState?(CWL("CarLife：车机已请求画面，正在等待关键帧"))
            if let cached = cachedKeyframe {
                cachedKeyframe = nil
                log?(CWL("补发握手前缓存的关键帧"))
                video(picture: cached.picture, keyframe: true, parameterSets: cached.parameterSets)
            }
            requestKeyframe(CWL("车机请求画面"))
        case 98314:
            streaming = false
            releaseTouches()
            onState?(CWL("CarLife：车机暂停了画面"))
        case 98389:
            if let code = try? proto().text(1) { log?(CWL("车机状态码 {1}", [String(describing: code.prefix(40))])) }
        case 425985, 425998:
            guard authenticated else { break }
            do { try touch(message.payload, raw: message.id == 425998) }
            catch { log?(CWL("忽略无效触控数据")) }
        case 425992:
            guard authenticated, let code = try? proto().number(1) else { break }
            let control = Self.control(forKey: code)
            if UserDefaults.standard.bool(forKey: "duylKeyDetect") {
                log?(CWL("方向盘按键检测：键码 {1}（{2}）", [String(describing: code), Self.keyName(forKey: code)]))
            }
            if let control { onControl?(control) }
        default:
            // Wired EA head units also speak small-id commands (capability/module/
            // audio/heartbeat space) we do not implement yet; log payload hex so a
            // car session shows exactly what to answer next.
            let smallIDNames: [Int: String] = [0x20: "反控触摸", 0x24: "麦克风", 0x26: "模块状态",
                                               0x35: "曲目元数据", 0x8028: "音频应答", 0x8046: "心跳/导航订阅"]
            log?(CWL("未知命令 ch{1} id={2} (0x{3}) {4} len={5} 前32字节={6}",
                     [String(message.channel), String(message.id),
                      String(message.id, radix: 16), smallIDNames[message.id] ?? "",
                      String(message.payload.count),
                      message.payload.prefix(32).map { String(format: "%02x", $0) }.joined()]))
            break
        }
    }

    /// 1.6.4 F: OpenXPlay sends a video bootstrap/placeholder frame
    /// before auth (video.before_auth/bootstrap/placeholder); ours only
    /// sends after 98313. Send cached keyframe on ch2 before MATCH.
    private func sendVideoBootstrap() {
        guard videoBootstrapOn else { return }
        if let cached = cachedKeyframe {
            let units = cached.parameterSets + cached.picture
            let data = units.reduce(into: Data()) { $0.append(contentsOf: [0, 0, 0, 1]); $0.append($1) }
            send(2, 131073, data)
            log?(CWL("实验F：MATCH前发video bootstrap占位关键帧 len={1}", [String(data.count)]))
        } else {
            requestKeyframe(CWL("实验F占位帧"))
            log?(CWL("实验F：无缓存关键帧，已请求关键帧（占位帧未发）"))
        }
    }

    /// Manual (non-matrix) handshake, honouring diagnostic toggles.
    private func sendManualHandshake(stamp huStamp: Int) {
        let d = UserDefaults.standard
        let stampEcho = d.bool(forKey: "duylDiagStampEcho")
        let order = d.integer(forKey: "duylDiagOrderVariant")
        let matchDouble = d.bool(forKey: "duylDiagMatchDouble")
        let matchOnly = d.bool(forKey: "duylDiagMatchOnly")
        let paced = d.bool(forKey: "duylDiagPacedSend")
        if matchOnly || baiduMode == 3 {
            send(1, 65538, CarLifeProtoWriter().number(1, 1).data, stamp: stampEcho ? huStamp : 0)
            log?(CWL("E2 MATCH单帧已发，等待60秒观察车机是否停发98305（不发整包）"))
            onState?(CWL("CarLife：E2 MATCH单帧实验中"))
            return
        }
        let st = stampEcho ? huStamp : 0
        let match = matchDouble ? CarLifeProtoWriter().number(1, 1).number(2, 2).data
                                : CarLifeProtoWriter().number(1, 1).data
        sendVideoBootstrap()
        sendBatch(match: match, stamp: st, order: order, paced: paced)
        onState?(CWL("CarLife：车机 {1} 已连接，正在认证", [String(describing: peer)]))
    }

    /// Whole handshake batch. Paced (1.5.5): MATCH, wait 300 ms, then
    /// FOREGROUND/SCREEN_ON/MD_INFO 100 ms apart; MODULE_STATUS +500 ms
    /// after the last frame. Non-paced keeps the immediate batch.
    private func sendBatch(match: Data, stamp st: Int, order: Int, paced: Bool) {
        // 1.7.1 Baidu order (after-hit.md #1): MATCH (type2) ->
        // MD_INFO (type3) -> FOREGROUND 65563 (type3, empty) at once;
        // Baidu doAfterConnectedAndProtocolMatched packs FG right
        // after phone info, and 1.7.0 omitting it stalled at 100%.
        // Mode 1/4 keep MODULE +500ms; mode 2 omits MODULE. Mode 5
        // falls through to the old batch below (type still applied).
        if baiduMode == 1 || baiduMode == 2 || baiduMode == 4 {
            huInfoFallbackSent = false
            send(1, 65538, match, stamp: st)
            sendDevice(stamp: st)
            send(1, 65563, stamp: st)
            if !authenticated, profile == .legacy { established(reason: CWL("FOREGROUND已发")) }
            if baiduMode != 2 {
                let finishBaidu: () -> Void = { [weak self] in self?.sendModuleStatus(force: true) }
                if let scheduleAfter { scheduleAfter(0.5, finishBaidu) } else { finishBaidu() }
            }
            log?(CWL("百度移植模式 {1}：MATCH→MD_INFO→FOREGROUND{2}，单缓冲写", [String(baiduMode), baiduMode == 2 ? "无MODULE" : "，MODULE+500ms"]))
            return
        }
        // 1.6.4 A: OpenXPlay original batch MATCH -> MD_INFO -> FOREGROUND,
        // no SCREEN_ON (65560 absent from its binary), MODULE_STATUS
        // +500 ms with 8-module dynamic payload (incl. module 5).
        if oxOrderOn {
            huInfoFallbackSent = false
            send(1, 65538, match, stamp: st)
            sendDevice(stamp: st)
            send(1, 65563, stamp: st)
            if !authenticated, profile == .legacy { established(reason: CWL("FOREGROUND已发")) }
            let finishOX: () -> Void = { [weak self] in self?.sendModuleStatus(force: true, oxPayload: true) }
            if let scheduleAfter { scheduleAfter(0.5, finishOX) } else { finishOX() }
            log?(CWL("实验A：OpenXPlay原序批 MATCH→MD_INFO→FOREGROUND，无SCREEN_ON，模块+500ms八模块动态载荷"))
            return
        }
        // 1.6.2: module-status timing (OpenXPlay earlyModuleStatus) and
        // early extras (feature-config flags / ch1 heartbeat pre-auth).
        let moduleTiming = effectiveModuleTiming ?? UserDefaults.standard.integer(forKey: "duylDiagModuleTiming")
        let earlyExtras = effectiveEarlyExtras ?? UserDefaults.standard.integer(forKey: "duylDiagEarlyExtras")
        var steps: [(isMatch: Bool, run: () -> Void)] = []
        if moduleTiming == 1 { steps.append((false, { [weak self] in self?.sendModuleStatus(force: true) })) }
        if order == 1 { steps.append((false, { [weak self] in self?.sendDevice(stamp: st) })) }
        steps.append((true, { [weak self] in self?.send(1, 65538, match, stamp: st) }))
        steps.append((false, { [weak self] in self?.send(1, 65563, stamp: st) }))
        steps.append((false, { [weak self] in self?.send(1, 65560, stamp: st) }))
        if order == 0 { steps.append((false, { [weak self] in self?.sendDevice(stamp: st) })) }
        let finish: () -> Void = { [weak self] in
            if order == 2 { self?.sendDevice(stamp: st) }
            if moduleTiming == 0 { self?.sendModuleStatus() }
            if earlyExtras == 1 || earlyExtras == 3 { self?.sendFeatureConfig() }
            if earlyExtras == 2 || earlyExtras == 3 { self?.send(1, 131074) }
        }
        if moduleTiming == 2 { steps.append((false, { [weak self] in self?.sendModuleStatus(force: true) })) }
        guard paced, let scheduleAfter else {
            steps.forEach { $0.run() }
            if let scheduleAfter { scheduleAfter(0.5, finish) } else { finish() }
            return
        }
        log?(CWL("节奏发送：MATCH后等300ms，帧间100ms"))
        var delay = 0.0
        for step in steps {
            if delay == 0 { step.run() } else { scheduleAfter(delay, step.run) }
            delay += step.isMatch ? 0.3 : 0.1
        }
        scheduleAfter(delay + 0.4, finish)
    }

    private func d_matrixOn() -> Bool { UserDefaults.standard.bool(forKey: "duylDiagAutoMatrix") }

    /// Auto-matrix combos: (matchDouble, stampEcho, mdFull, order,
    /// matchOnly, mergeWrite, protocolMode 0auto/1=4.x/2=3.x,
    /// waitStream, paced, idempotent, splitWrite, noOuter,
    /// outerLenPlus8, inner12, silence15, eventSplit, btIdentity, eaTiming, publishMode) — 1.6.1 session groups first.
    /// HU repeat advances combo (idempotent combos re-answer first;
    /// silence combo holds repeats for 15 s before advancing).
    static let matrixCombos: [(Bool, Bool, Bool, Int, Bool, Bool, Int, Bool, Bool, Bool, Bool, Bool, Bool, Bool, Bool, Bool, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int)] = [
    // 1.7.0 three session layers, one package rotation (user order):
    // #0 Baidu CarLife full (type2/3 + Baidu order + single-buffer),
    // #1 OpenXPlay session (ident full table + main-loop scheduling
    //    + original batch order + statistics/trigger resume),
    // #2 Crelay session (ident tiers/pairing gate default + split
    //    write granularity + wait-stream confirm + RunLoop Common),
    // #3-7 Baidu controls (no MODULE / MATCH only / all type3 /
    //    type2/3 old order / stamp=0 baseline). Then old 91. Total 99.
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,0,1,0,0,0,0,0),
    (false,false,false,0,false,false,0,true,false,false,true,false,false,false,false,false,0,0,0,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,2),
    (false,false,false,0,true,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,3),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,4),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,5),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,6),
    // 1.6.3 front groups (btPeripheral, modulePeriodic1s, reopenEA,
    // preAfterOpen): A BT-peripheral bg, B module 1s, C reopen EA,
    // D pre-send after stream open (preHandshake=1), A+B, C+B.
    // 1.6.4 OpenXPlay-benchmark front five (oxOrder, oxIdent,
    // oxMainLoop, oxPlugin, oxTrigger): A original batch, B ident
    // table replica, C main-RunLoop one-write, D endpoint plugin
    // sequence, E statistics/resume+tick. B/C/D session-level.
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,1,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,1,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,0,0,0,0,0),
    // 1.6.4 F/G/H after front five (videoBootstrap, heartbeatMode
    // 0=1s/1=5s/2=off, rebuildSession): F placeholder pre-MATCH,
    // G heartbeat 5s, G heartbeat off, H rebuild after 3 repeats.
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,2,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,0,0),
    // 1.6.4 I dual-outer-frame (github-similar VW Tharu): inner
    // header and payload each in own outer frame (dualOuter).
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,1,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,1,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,1,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,1,0,0,0,0,0,0,1,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,1,1,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,1,1,0,0,0,0,0,0,0,0,0,0,0),
    // 1.6.2 matrix-external factors first (runLoopCommon, preHandshake
    // 0none/1FG+SCREEN/2MODULE/3MATCH, moduleTiming 0+500ms/1before
    // MATCH/2immediate/3omit, mdVersion 0custom/1=2.0.0/2omit,
    // earlyExtras 0none/1feature-config/2heartbeat/3both).
    // runLoop/preHandshake are session-level (restart-resume like 1.6.1).
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,2,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,3,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,2,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,3,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,2,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,2,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,1,0,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,1,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,1,1,3,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    // 1.6.1 EXPERIMENT session-level groups first (btIdentity, eaTiming
    // 0pairing-after/1before/2after-stream, publish 0both/1endpoint/2none).
    // Mismatch with applied session holds matrix and resumes after restart.
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,2,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,2,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,1,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,1,0,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,1,2,2,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    // 1.6.0: A single MATCH + 15 s absolute silence, B hasSpace-event
    // split-write, then 1.5.9 order unchanged (#2-52). Total 53.
    (false,false,false,0,true,false,0,false,false,false,false,false,false,false,true,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,true,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    // extra fields: splitWrite, noOuter, outerLenPlus8, inner12
    (false,false,false,0,false,false,0,false,false,false,true,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,true,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,true,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,false,false,false,false,true,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,true,false,0,false,false,false,true,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,true,false,true,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,true,true,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,true,false,0,false,false,0,false,false,false,true,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,true,false,0,false,false,false,false,true,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,true,false,0,false,false,false,false,false,false,true,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,true,false,0,false,false,false,false,false,true,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,true,false,false,true,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (true,true,true,0,false,false,0,false,false,false,true,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,1,false,false,false,true,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,2,false,false,false,true,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    // legacy combos (pre-1.5.8 order preserved)
    (false,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (true,false,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,true,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,true,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,1,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,2,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,true,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,true,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,1,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,2,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (true,true,false,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (true,false,true,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,true,true,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (true,true,true,0,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,true,false,0,true,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (true,false,false,0,true,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,true,true,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,true,false,0,false,true,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,true,1,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,true,2,false,false,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (true,true,true,1,false,true,1,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (true,true,true,2,false,true,2,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,true,1,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,true,false,1,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,true,false,2,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (true,true,true,0,false,true,0,false,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,true,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,true,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,false,true,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,true,true,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,true,false,true,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,false,true,true,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,false,false,0,false,false,0,true,true,true,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,true,false,0,false,false,0,true,false,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (false,true,true,0,false,false,0,false,true,false,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    (true,false,false,0,false,false,0,false,false,true,false,false,false,false,false,false,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),
    ]

    private func sendMatrixCombo(stamp huStamp: Int) {
        let c = Self.matrixCombos[matrixIndex]
        let (matchDouble, stampEcho, mdFull, order, matchOnly, merge, protoMode, waitStream, paced, idempotent, split, noOuter, outerPlus8, inner12, silence15, eventSplit, btId, eaTiming, publishMode, runLoopCommon, preHandshake, moduleTiming, mdVersion, earlyExtras, btPeripheral, modulePeriodic, reopenEA, preAfterOpen, oxOrder, oxIdent, oxMainLoop, oxPlugin, oxTrigger, videoBootstrap, heartbeatMode, rebuildSession, dualOuter, baiduMode) = c
        let dflt = UserDefaults.standard
        if btId != dflt.integer(forKey: "duylDiagAppliedBT") || eaTiming != dflt.integer(forKey: "duylDiagAppliedEA")
            || publishMode != dflt.integer(forKey: "duylDiagAppliedPublish")
            || runLoopCommon != dflt.integer(forKey: "duylDiagAppliedRunLoop")
            || preHandshake != dflt.integer(forKey: "duylDiagAppliedPreHandshake")
            || preAfterOpen != dflt.integer(forKey: "duylDiagAppliedPreAfterOpen")
            || reopenEA != dflt.integer(forKey: "duylDiagAppliedReopenEA")
            || oxIdent != dflt.integer(forKey: "duylDiagAppliedOXIdent")
            || oxMainLoop != dflt.integer(forKey: "duylDiagAppliedOXMainLoop") {
            // 1.6.8: btPeripheral + oxPlugin permanently disabled (crash), not
            // session factor; combo #3 runs as baseline, no restart.
            dflt.set(btId == 1, forKey: "duylDiagBluetoothIdentity")
            dflt.set(eaTiming, forKey: "duylDiagEATiming")
            dflt.set(publishMode, forKey: "duylDiagPublishMode")
            dflt.set(runLoopCommon == 1, forKey: "duylDiagRunLoopCommon")
            dflt.set(preHandshake, forKey: "duylDiagPreHandshake")
            dflt.set(false, forKey: "duylDiagBTPeripheral") // 1.6.8 permanently disabled (crash)
            dflt.set(preAfterOpen == 1, forKey: "duylDiagPreAfterOpen")
            dflt.set(reopenEA == 1, forKey: "duylDiagReopenEA")
            dflt.set(oxIdent == 1, forKey: "duylDiagOXIdent")
            dflt.set(oxMainLoop == 1, forKey: "duylDiagOXMainLoop")
            dflt.set(false, forKey: "duylDiagOXPlugin") // 1.6.7 permanently disabled
            dflt.set(matrixIndex, forKey: "duylDiagMatrixResumeIndex")
            matrixHoldSession = true
            log?(CWL("实验组组合 #{1} 会话因素与当前会话不一致：已写入开关，请停止后重新启动，矩阵自动从本组继续",
                     [String(matrixIndex)]) +
                 " 蓝牙身份=\(btId) EA时机=\(eaTiming) publish=\(publishMode) RunLoopCommon=\(runLoopCommon) 握手前预发=\(preHandshake) 蓝牙外设后台=\(btPeripheral) 预发流open后=\(preAfterOpen) 重开EA=\(reopenEA) OX识别整表=\(oxIdent) OX主循环调度=\(oxMainLoop) OX端点插件=\(oxPlugin)")
            onState?(CWL("CarLife：实验组需重启会话（组合 #{1}）", [String(matrixIndex)]))
            emitMatrixProgress(holdRestart: true)
            return
        }
        matrixHoldSession = false
        // 1.6.9: persist the running combo as the resume index (was:
        // removed). A restart resumes this combo, and the wired
        // no-first-packet watchdog can identify/skip exactly this
        // combo. Cleared when the matrix finishes.
        dflt.set(matrixIndex, forKey: "duylDiagMatrixResumeIndex")
        effectiveMDFull = mdFull
        effectiveModuleTiming = moduleTiming
        effectiveMDVersion = mdVersion
        effectiveEarlyExtras = earlyExtras
        effectiveModulePeriodic = modulePeriodic == 1
        effectiveOXOrder = oxOrder == 1
        effectiveOXTrigger = oxTrigger == 1
        effectiveVideoBootstrap = videoBootstrap == 1
        effectiveHeartbeatMode = heartbeatMode
        effectiveRebuildSession = rebuildSession == 1
        effectiveBaiduMode = baiduMode
        UserDefaults.standard.set((1...5).contains(baiduMode), forKey: "duylDiagEffectiveSingleBuffer")
        rebuildRepeatCount = 0
        UserDefaults.standard.set(merge, forKey: "duylDiagEffectiveMergeWrite")
        // 1.5.8: frame-format/split factors via Effective keys so manual
        // switches are not clobbered; EALink/flush read Effective in matrix.
        UserDefaults.standard.set(split, forKey: "duylDiagEffectiveSplitWrite")
        UserDefaults.standard.set(noOuter, forKey: "duylDiagEffectiveNoOuter")
        UserDefaults.standard.set(outerPlus8, forKey: "duylDiagEffectiveOuterLenPlus8")
        UserDefaults.standard.set(inner12, forKey: "duylDiagEffectiveInner12")
        UserDefaults.standard.set(eventSplit, forKey: "duylDiagEffectiveEventSplitWrite")
        UserDefaults.standard.set(dualOuter == 1, forKey: "duylDiagEffectiveDualOuter")
        if protoMode != 0 { profile = Profile(major: protoMode == 1 ? 4 : 3) }
        log?(CWL("自动矩阵组合 #{1}/{2}：MATCH{3} stamp回显={4} MD补字段={5} 顺序={6} 单帧={7} 合并写={8} 协议={9} 等推流={10} 节奏={11} 幂等={12}",
                 [String(matrixIndex), String(Self.matrixCombos.count - 1),
                  matchDouble ? "双字段" : "单字段", stampEcho ? "开" : "关",
                  mdFull ? "开" : "关", String(order), matchOnly ? "开" : "关",
                  merge ? "开" : "关", protoMode == 1 ? "4.x" : protoMode == 2 ? "3.x" : "自动",
                  waitStream ? "开" : "关", paced ? "开" : "关", idempotent ? "开" : "关"]) +
                 " 分写=\(split ? "开" : "关") 裸内帧=\(noOuter ? "开" : "关") 长度含自身=\(outerPlus8 ? "开" : "关") 内头12B=\(inner12 ? "开" : "关") 长静默15秒=\(silence15 ? "开" : "关") 事件分写=\(eventSplit ? "开" : "关") RunLoopCommon=\(runLoopCommon) 握手前预发=\(preHandshake) 模块时机=\(moduleTiming) MD版本字段=\(mdVersion) 早期附加=\(earlyExtras) 蓝牙外设后台=\(btPeripheral) 模块周期1秒=\(modulePeriodic) 重开EA=\(reopenEA) 预发流open后=\(preAfterOpen) OX原序=\(oxOrder) OX识别整表=\(oxIdent) OX主循环调度=\(oxMainLoop) OX端点插件=\(oxPlugin) OX触发兜底=\(oxTrigger) 视频占位前置=\(videoBootstrap) 心跳节奏=\(heartbeatMode) 整会话重建=\(rebuildSession) 双外帧=\(dualOuter) 百度模式=\(baiduMode) 会话层=\(matrixIndex == 0 ? "百度CarLife" : matrixIndex == 1 ? "OpenXPlay" : matrixIndex == 2 ? "Crelay" : matrixIndex <= 7 ? "百度对照" : "旧矩阵")")
        emitMatrixProgress()
        if waitStream, !streamReady {
            pendingWaits = 0
            pendingHandshake = { [weak self] in self?.sendMatrixCombo(stamp: huStamp) }
            log?(CWL("自动矩阵组合 #{1} 等CarPlay推流后再答MATCH", [String(matrixIndex)]))
            return
        }
        let st = stampEcho ? huStamp : 0
        let match = matchDouble ? CarLifeProtoWriter().number(1, 1).number(2, 2).data
                                : CarLifeProtoWriter().number(1, 1).data
        sendVideoBootstrap()
        if matchOnly {
            send(1, 65538, match, stamp: st)
            if silence15 {
                matrixSilenceUntil = .now() + 15; matrixSilenceRepeats = 0
                log?(CWL("自动矩阵组合 #{1} 单发MATCH后绝对静默15秒（重发不答、不推进）", [String(matrixIndex)]))
            }
            return
        }
        sendBatch(match: match, stamp: st, order: order, paced: paced)
    }

    private func established(reason: String) {
        authenticated = true
        onState?(CWL("CarLife：已与车机 {1} 建立会话（{2}）", [String(describing: peer), String(describing: reason)]))
    }

    private func sendDevice(stamp: Int = 0) {
        guard !deviceSent else { return }
        var w = CarLifeProtoWriter().text(1, "Android")
        if effectiveMDFull ?? UserDefaults.standard.bool(forKey: "duylDiagMDInfoFull") {
            // Diagnostic: fill optional CarlifeDeviceInfo string fields.
            w = w.text(2, "DuylCarPlay").text(3, "unknown").text(5, "arm64-v8a")
                 .text(6, "DuylCarPlay").text(7, "DuylCarPlay").text(8, "DuylCarPlay/Relay")
                 .text(9, "DuylCarPlay").text(10, "DuylCarPlay").text(11, "1")
                 .text(12, Self.brand).text(15, "Relay").text(16, "unknown")
                 .text(21, "REL").text(22, "1").text(23, "1")
        }
        // 1.6.2: MD_INFO field24 version variants 0=custom(4.0.0) 1=2.0.0
        // (match HU declaration) 2=omit field entirely.
        let mdVersion = effectiveMDVersion ?? UserDefaults.standard.integer(forKey: "duylDiagMDVersion")
        w = w.text(4, Self.brand).text(14, Self.model).text(20, Self.sdk)
        if mdVersion == 1 { w = w.text(24, "2.0.0") }
        else if mdVersion != 2 { w = w.text(24, UserDefaults.standard.string(forKey: "duylCarLifeCustomVersion") ?? "4.0.0") }
        send(1, 65540, w.data, stamp: stamp)
        deviceSent = true
    }

    /// MODULE_STATUS 0x10026: cnt=7, (moduleID,statusID) pairs per headswap
    /// CarLife 2.0 handshake doc (major>=2); 44-byte body.
    private func sendModuleStatus(force: Bool = false, oxPayload: Bool = false) {
        guard active, force || profile != nil else { return }
        // 1.6.4 A: OpenXPlay 8 modules [1,2,3,4,5,6,8,9], dynamic status
        // (module 1 = direction, 2/3 = booleans; exact values unconfirmed,
        // 1 = active assumed). Ours: 7 modules all-zero, no module 5.
        let modules: [Int64] = oxPayload ? [1, 2, 3, 4, 5, 6, 8, 9] : [1, 2, 3, 4, 6, 8, 9]
        var writer = CarLifeProtoWriter().number(1, Int64(modules.count))
        for module in modules {
            let status: Int64 = oxPayload && module <= 3 ? 1 : 0
            writer = writer.bytes(2, CarLifeProtoWriter().number(1, module).number(2, status).data)
        }
        send(1, 65574, writer.data)
    }

    /// 1.6.2 experiment: feature-config flags early (normally only after
    /// auth 98380). Same payload as the post-auth send; timing is the variable.
    private func sendFeatureConfig() {
        let flags: [(String, Int64)] = [("AAC_SUPPORT", 0), ("CONTENT_ENCRYPTION", 0), ("CONNECT_TYPE", 5)]
        var writer = CarLifeProtoWriter().number(1, Int64(flags.count))
        for (key, value) in flags { writer = writer.bytes(2, CarLifeProtoWriter().text(1, key).number(2, value).data) }
        send(1, 65617, writer.data)
    }

    /// 1.6.2 experiment: content sent at EA open, before HU version frame
    /// (ours normally sends nothing first). 1=FOREGROUND+SCREEN_ON,
    /// 2=MODULE_STATUS, 3=MATCH single-field.
    func sendPreHandshake(mode: Int) {
        switch mode {
        case 1: send(1, 65563); send(1, 65560)
        case 2: sendModuleStatus(force: true)
        case 3: send(1, 65538, CarLifeProtoWriter().number(1, 1).data)
        default: return
        }
        log?(CWL("握手前预发模式 {1}（EA 打开即发，不等车机版本帧）", [String(mode)]))
    }

    // MARK: Video

    /// 1.5.8: owner backfills stream state when EA session is created
    /// after CarPlay already started streaming (frames before session
    /// existed never reached video(), so wait-stream could never pass).
    func markStreamReady(backfilled: Bool = false) {
        guard !streamReady else { return }
        streamReady = true
        if backfilled { log?(CWL("CarPlay推流状态回填：EA建立前已在推流")) }
        if let pending = pendingHandshake {
            pendingHandshake = nil; pendingWaits = 0
            log?(CWL("CarPlay推流已到，执行挂起的握手"))
            pending()
        }
    }

    func video(picture: [Data], keyframe: Bool, parameterSets: [Data]) {
        guard active else { return }
        markStreamReady()
        if !(authenticated && streaming) {
            if keyframe { cachedKeyframe = (picture, parameterSets) }
            return
        }
        guard let videoLink = channels[2], let profile else { return }
        if waitingForKeyframe {
            guard keyframe else { return }
            waitingForKeyframe = false
        } else if !keyframe, videoLink.pendingBytes > skipPendingBytes {
            // Never drop a single dependent frame: skip the rest of this GOP and ask for an IDR.
            waitingForKeyframe = true; skips += 1
            if skips == 1 || skips % 10 == 0 { log?(CWL("车机网络跟不上，跳到下一个关键帧（第 {1} 次）", [String(describing: skips)])) }
            requestKeyframe(CWL("网络积压"))
            return
        }
        func annexB(_ units: [Data]) -> Data {
            units.reduce(into: Data()) { $0.append(contentsOf: [0, 0, 0, 1]); $0.append($1) }
        }
        var units = picture
        if keyframe {
            switch profile {
            case .current:
                units = parameterSets + picture
            case .legacy:
                // A 3.x receiver keeps the first parameter sets and supplies them itself after a
                // decoder reset, but only to a keyframe whose first NAL is the IDR slice.
                let idr = Array(picture.drop { VideoCodec.h264.nalType($0) != 5 })
                if !idr.isEmpty {
                    units = (parameterSetsSent ? [] : parameterSets) + idr
                    parameterSetsSent = true
                }
            }
        }
        guard send(2, 131073, annexB(units)) else { return }
        framesSent += 1
        if framesSent == 1 {
            onState?(CWL("CarLife：正在向车机 {1} 发送 CarPlay 画面", [String(describing: peer)]))
            log?(CWL("连接成功：首帧已发往车机，车机应显示 CarPlay 画面"))
            onConnected?()
        }
    }

    private func sendHeartbeat() {
        lastHeartbeatAt = DispatchTime.now()
        if !heartbeatLogged {
            heartbeatLogged = true
            log?(CWL("心跳 131074 已启动（解门控，收98305起每1秒）"))
        }
        send(channels[2] != nil ? 2 : 1, 131074)
    }

    func tick() {
        guard active, profile != nil else { return }
        // 1.6.3 B: MODULE_STATUS resent every 1 s tick until authenticated.
        if effectiveModulePeriodic ?? UserDefaults.standard.bool(forKey: "duylDiagModulePeriodic"), !authenticated {
            sendModuleStatus(force: true)
        }
        // MD_INFO goes out in the start batch right after MATCH (1.5.0);
        // tick only handles heartbeat/keyframe refresh.
        let now = DispatchTime.now().uptimeNanoseconds
        // 1.6.4 G: heartbeat cadence 0=1s default, 1=5s, 2=off
        // (OpenXPlay heartbeat timeout 15000 ms; ours 1 s).
        let heartbeatInterval: UInt64 = heartbeatMode == 1 ? 5_000_000_000 : 1_000_000_000
        // 1.7.1: heartbeat due on its own clock (tick is 1 s; 0.9x
        // threshold lands one heartbeat per tick, not every other).
        let heartbeatDue = heartbeatMode != 2
            && (lastHeartbeatAt == nil
                || now - lastHeartbeatAt!.uptimeNanoseconds >= heartbeatInterval * 9 / 10)
        if oxTriggerOn {
            // 1.6.4 E tick fallbacks: heartbeat not gated on authenticated;
            // legacy MD +2 s no video -> 65642; current 3 s no challenge
            // -> 65611. Each once per session.
            if heartbeatDue { sendHeartbeat() }
            let age = versionAt.map { Double(now - $0.uptimeNanoseconds) / 1e9 } ?? 0
            if profile == .legacy, deviceSent, !streaming, age >= 2, !oxTick65642Sent {
                oxTick65642Sent = true; send(1, 65642)
                log?(CWL("实验E：legacy MD后2秒无视频，tick兜底发65642"))
            }
            if profile == .current, !authAnswered, age >= 3, !oxTick65611Sent {
                oxTick65611Sent = true; send(1, 65611, CarLifeProtoWriter().number(1, 1).data)
                log?(CWL("实验E：current 3秒无挑战，tick兜底发65611"))
            }
        } else if heartbeatDue {
            // 1.7.1 (after-hit.md #2): heartbeat ungated. Baidu
            // packHearBeatMessage sends ch2 131074 body=0 (12B inner
            // header, 2nd field 0) periodically from 98305, without
            // waiting for video negotiation/authenticated; gating it
            // deadlocked (HU never sent 98311, we never heartbeated).
            sendHeartbeat()
        }
        // Some head units only recover from decoder resets at a keyframe; keep them regular.
        if streaming, now - lastKeyframeRequest.uptimeNanoseconds >= 1_500_000_000 { requestKeyframe(nil) }
    }

    private func requestKeyframe(_ reason: String?) {
        lastKeyframeRequest = .now()
        onKeyframeRequest?(reason ?? CWL("定期刷新"))
    }

    func transportFailure() -> String? {
        if channels.values.contains(where: \.stalled) { return CWL("车机连接写入超时") }
        if !authenticated, DispatchTime.now().uptimeNanoseconds - createdAt.uptimeNanoseconds >= 30_000_000_000 { return CWL("车机认证超时") }
        return nil
    }

    @discardableResult
    private func send(_ channel: Int, _ id: Int, _ payload: Data = Data(), stamp: Int = 0) -> Bool {
        guard active, let link = channels[channel] else { return false }
        // 1.7.0: ch1 inner-header 2nd field = type (Baidu wire):
        // MATCH 65538 -> 2, other phone-initiated control frames -> 3
        // (mode 4: all 3). Media channels untouched. Mode 0/6 keep
        // the caller's stamp (old baseline / stamp-echo diagnostics).
        // 1.7.1 (after-hit.md #6) type exceptions, confirmed in all
        // three apps: FEATURE_CONFIG 65617 -> 1, AUTHEN_RESULT
        // 65611 -> 2, metadata 65589 (0x10035) -> 0.
        var wireStamp = stamp
        if channel == 1, (1...5).contains(baiduMode) {
            if baiduMode == 4 { wireStamp = 3 }
            else {
                switch id {
                case 65538, 65611: wireStamp = 2
                case 65617: wireStamp = 1
                case 65589: wireStamp = 0
                default: wireStamp = 3
                }
            }
        }
        do {
            let message = try crypto.transform(CarLifeMessage(channel: channel, id: id, payload: payload, stamp: wireStamp), encrypt: true)
            if id != 131073, id != 131074 { log?(CWL("发 ch{1} id={2} len={3}", [String(channel), String(id), String(payload.count)])) }
            link.write(try CarLifeFraming.encode(message))
            lastSent = .now()
            return true
        } catch {
            log?(CWL("发送失败：{1}", [String(describing: error.localizedDescription)])); return false
        }
    }

    // MARK: Input

    /// Action (low byte): 0 down, 1 up, 2 move, 3 cancel, 5 pointer down, 6 pointer up (index in bits 8–15).
    private func touch(_ payload: Data, raw: Bool) throws {
        var contacts: [(id: Int, x: Int, y: Int)] = []
        let action: Int
        if raw {
            let bytes = [UInt8](payload)
            try require(bytes.count >= 4 && (bytes.count - 4) % 5 == 0 && (bytes.count - 4) / 5 <= 10, "invalid_touch")
            action = Int(Int32(bitPattern: UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])))
            var offset = 4
            while offset < bytes.count {
                contacts.append((Int(bytes[offset]), Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]),
                                 Int(bytes[offset + 3]) << 8 | Int(bytes[offset + 4])))
                offset += 5
            }
        } else {
            let proto = try CarLifeProto(parsing: payload)
            guard let value = proto.number(1) else { throw CarLifeError.protocolViolation("invalid_touch") }
            action = Int(truncatingIfNeeded: value)
            if let x = proto.number(2), let y = proto.number(3) { contacts.append((0, Int(x), Int(y))) }
            else { try require([1, 3, 6].contains(action & 255), "invalid_touch") }
            let px = Int(proto.number(4) ?? 0), py = Int(proto.number(5) ?? 0)
            if px != 0 || py != 0 { contacts.append((1, px, py)) }
        }
        let masked = action & 255
        try require([0, 1, 2, 3, 5, 6].contains(masked), "invalid_touch")
        func point(_ c: (id: Int, x: Int, y: Int)) -> TouchPoint {
            TouchPoint(id: c.id, x: min(max(Double(c.x) / Double(width), 0), 1), y: min(max(Double(c.y) / Double(height), 0), 1))
        }
        let valid = contacts.filter { (0...9).contains($0.id) }
        func merge(_ update: [(id: Int, x: Int, y: Int)]) {
            for contact in update {
                if let index = touches.firstIndex(where: { $0.id == contact.id }) { touches[index] = point(contact) }
                else { touches.append(point(contact)) }
            }
        }
        switch masked {
        case 1, 3:
            // Move to the release position first, so the lift happens where the finger was.
            let moved = valid.filter { contact in touches.contains { $0.id == contact.id } }
            if !moved.isEmpty { merge(moved); onTouches?(touches) }
            touches.removeAll()
        case 6:
            let releasedIndex = (action >> 8) & 255
            let releasedID = contacts.indices.contains(releasedIndex) ? contacts[releasedIndex].id
                : touches.indices.contains(releasedIndex) ? touches[releasedIndex].id : nil
            merge(valid)
            if let releasedID {
                // Report the lift position first, then release that finger.
                onTouches?(touches)
                touches.removeAll { $0.id == releasedID }
            }
        default:
            var seen = Set<Int>()
            touches = valid.filter { seen.insert($0.id).inserted }.map(point)
        }
        onTouches?(touches)
    }

    private func releaseTouches() {
        guard !touches.isEmpty else { return }
        touches.removeAll(); onTouches?([])
    }

    /// Standard Android/CarLife key names for the steering-wheel key detector log.
    static func keyName(forKey code: Int64) -> String {
        switch code {
        case 3: return CWL("主页")
        case 4: return CWL("返回")
        case 5: return CWL("接听")
        case 6: return CWL("挂断")
        case 19, 21: return CWL("上一项")
        case 20, 22: return CWL("下一项")
        case 23, 66: return CWL("选择/确认")
        case 24: return CWL("音量+")
        case 25: return CWL("音量-")
        case 79, 85, 126, 127: return CWL("播放/暂停")
        case 86: return CWL("停止")
        case 87: return CWL("下一曲")
        case 88: return CWL("上一曲")
        case 164: return CWL("静音")
        case 219, 231: return CWL("语音/Siri")
        default: return CWL("未映射")
        }
    }

    /// Android key codes are the only mapping this transport supplies; unknown keys stay local.
    private static func control(forKey code: Int64) -> CarPlayControl? {
        switch code {
        case 3: .home
        case 4: .back
        case 19, 21: .knobPrevious
        case 20, 22: .knobNext
        case 23, 66: .select
        case 79, 85: .playPause
        case 87: .next
        case 88: .previous
        case 219, 231: .siri
        default: nil
        }
    }

    func close(reason: String) {
        guard active else { return }
        active = false
        log?(CWL("会话结束：{1}（已发送 {2} 帧）", [String(describing: reason), String(describing: framesSent)]))
        channels.values.forEach { $0.close() }
        channels.removeAll()
        releaseTouches()
    }
}


/// Splits Annex-B access units and feeds a session; shared by wireless and wired outputs.
final class CarLifeVideoFeeder {
    private var parameters = VideoParameterSets(codec: .h264)
    private var warnedCodec = false
    var onLog: ((String) -> Void)?
    func reset() { parameters = VideoParameterSets(codec: .h264); warnedCodec = false }
    func append(_ accessUnit: Data, codec: VideoCodec, to session: CarLifeSession?) {
        guard codec == .h264 else {
            if !warnedCodec { warnedCodec = true; onLog?(CWL("CarLife 只支持 H.264，当前 CarPlay 输出 {1}，已忽略画面", [String(describing: codec.displayName)])) }
            return
        }
        guard let units = try? AnnexB.units(in: accessUnit) else { return }
        var picture: [Data] = []
        var keyframe = false
        for unit in units {
            if codec.parameterSet(unit) != nil { _ = parameters.absorb(unit); continue }
            if codec.isRandomAccess(unit) { keyframe = true }
            picture.append(unit)
        }
        guard !picture.isEmpty, let session, parameters.isComplete else { return }
        session.video(picture: picture, keyframe: keyframe, parameterSets: parameters.ordered)
    }
}
