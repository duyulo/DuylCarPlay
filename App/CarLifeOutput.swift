// SPDX-FileCopyrightText: 2026 OpenXPlay.org
// SPDX-License-Identifier: AGPL-3.0-only
// Swift port of OpenXPlay-Stream kotlin/carlife (CarlifeFraming, Proto, CarlifeCrypto, CarlifeInput,
// CarlifeSession, CarlifeAudio, CarlifeOutput, ReceiverProfile). Experimental; see THIRD_PARTY_NOTICES.txt.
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
/// connects in. Video is H.264 Annex-B on channel 2.
/// ch3 音乐、ch4 提示、ch5 语音/通话下行。ch5 上行仅接收车机麦 0x58001。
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
    /// 1.8.3 自动会话层判定信号：98305 到达/重复、98313 推流请求（主线程）。
    var onHandshakeEvent: ((Int) -> Void)?
    /// Every finger the head unit holds, normalized 0…1; an empty list releases them.
    var onTouches: (([TouchPoint]) -> Void)?
    var onControl: ((CarPlayControl) -> Void)?
    var onKeyframeRequest: ((String) -> Void)?
    /// 车机麦克风上行（ch5 0x58001）。
    var onCarMicPCM: ((Data, Int, Int) -> Void)?
    /// 1.10.2: forward car-mic MODULE_STATUS trigger to session.
    func setCarMicOpen(_ open: Bool, isCall: Bool = false, preserveCallState: Bool = false) {
        queue.async { [weak self] in self?.session?.setCarMicOpen(open, isCall: isCall, preserveCallState: preserveCallState) }
    }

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

    func appendAudio(_ event: CarLifeAudioEvent) {
        queue.async { [weak self] in self?.session?.audio(event) }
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
        session.onConnected = { [weak self] in DispatchQueue.main.async { self?.onConnected?() } }
        session.onHandshakeEvent = { [weak self] id in DispatchQueue.main.async { self?.onHandshakeEvent?(id) } }
        session.onTouches = { [weak self] in self?.onTouches?($0) }
        session.onControl = { [weak self] in self?.onControl?($0) }
        session.scheduleAfter = { [weak self] delay, work in self?.queue.asyncAfter(deadline: .now() + delay) { work() } }
        session.onKeyframeRequest = { [weak self] in self?.onKeyframeRequest?("CarLife：\($0)") }
        session.onCarMicPCM = { [weak self] data, channel, id in self?.onCarMicPCM?(data, channel, id) }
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

private extension CarLifeAudioStream.Lane {
    var messages: (start: Int, data: Int, end: Int) {
        switch self {
        case .music: (196609, 196614, 196610)
        case .prompt: (262145, 262147, 262146)
        case .voice: (327682, 327683, 327684)
        }
    }
}

/// 检测只在有线会话队列运行。每组新建下行流，原通话的 SETUP、编码和上行连接不变。
private final class CallProbe {
    static let lanes = [5, 3, 4, 5, 3, 4]
    static let seconds = 9
    let meter: CallUplinkMeter
    let update: (CallProbeStatus) -> Void
    var index = 0
    var source = CarLifeAudioStream(type: 100, audioType: "telephony", rate: 48_000,
                                    channels: 1, plan: 2, overrideChannel: 0)
    var started = 0.0
    var received = 0, peak = 0, written = 0, micFrames = 0, cueBytes = 0
    var speechStart: CallUplinkMeter.Counts?
    var heardCue = false, heardVoice = false, heardUplink = false
    var waitingForSubmit = false
    var results: [String] = []
    var summary: [String] = []
    var relayMic: Bool { index >= 3 }
    var title: String { "第\(index + 1)组 \(relayMic ? "B" : "A") · ch\(source.lane.rawValue)" }
    let manualChecks: () -> [String: Bool]

    init(meter: CallUplinkMeter, update: @escaping (CallProbeStatus) -> Void,
         manualChecks: @escaping () -> [String: Bool]) {
        self.meter = meter
        self.update = update
        self.manualChecks = manualChecks
    }

    /// 低音量双音仅发给车机，不注入麦克风、不调用 iOS 播放器；与真人下行分开计数。
    static func cue(channels: Int) -> Data {
        var data = Data(capacity: 24_000 * channels * 2)
        for i in 0..<24_000 {
            let j = i % 12_000
            let envelope = Double(max(0, min(480, j, 9_600 - j))) / 480
            let angle = 2 * Double.pi * (i < 12_000 ? 520.0 : 720.0) * Double(j) / 48_000
            let value = UInt16(bitPattern: Int16(1800 * envelope * sin(angle)))
            for _ in 0..<channels {
                data.append(UInt8(truncatingIfNeeded: value))
                data.append(UInt8(value >> 8))
            }
        }
        return data
    }

    func show(elapsed: Int, waitingForSubmit: Bool = false) {
        let instruction: String
        if waitingForSubmit {
            instruction = "本组已结束，请选择人工结果后点「提交本组」"
        } else if elapsed < 2 { instruction = "听车机，听见两声就点「听到车机提示音」" }
        else if elapsed < 5 { instruction = "听对方数数，听见人声就点下方按钮" }
        else { instruction = "请说：“第\(index + 1)组，一二三”，重复两遍" }
        let tx = meter.snapshot()
        let marks = [heardCue ? "已标提示音" : "", heardVoice ? "已标人声" : "",
                     heardUplink ? "已标对方听到我" : ""].filter { !$0.isEmpty }
        let detail = "车机麦 \(micFrames) 帧 · 有电平上行 \(tx.audible) 包\n通话下行峰值 \(peak) · 已送车机 \(written) 字节\n" +
            (marks.isEmpty ? (waitingForSubmit ? "未标记人工结果" : "听见对应声音后点下方标记") : marks.joined(separator: " / "))
        update(CallProbeStatus(step: source.id,
            prompt: waitingForSubmit
                ? "\(title)  /  共6组  ·  已结束\n\(instruction)"
                : "\(title)  /  共6组  ·  \(max(0, Self.seconds - elapsed)) 秒\n\(instruction)",
            detail: detail, waitingForSubmit: waitingForSubmit,
            manualChecks: manualChecks()))
    }

    func finishStep(partial: Bool, log: ((String) -> Void)?) {
        let tx = meter.snapshot()
        let speech = speechStart.map { "有电平=\(tx.audible - $0.audible)/采集=\(tx.packets - $0.packets)" } ?? "未测"
        let mic = micFrames == 0 ? "无回传" : (tx.audible == 0 ? "电平低或无编码" : "有电平\(tx.audible)包")
        let rx = received == 0 ? "未收包" : (peak <= 32 ? "电平低" : (written == 0 ? "未送出" : "有数据"))
        let label = title + (partial ? "（未完成）" : "")
        summary.append("\(label)  麦：\(mic)；下行：\(rx)" +
            (heardCue ? "；听到提示" : "") + (heardVoice ? "；听到人声" : "") +
            (heardUplink ? "；对方听到我" : ""))
        let line = "\(label) | 下行收包=\(received) 峰值=\(peak) 送车机PCM=\(written)B 提示音=\(cueBytes)B" +
            " | 车机麦帧=\(micFrames) 编码包=\(tx.packets) 有电平包=\(tx.audible) 峰值=\(tx.peak) 补静音=\(tx.padding)" +
            " | 报组时\(speech)" +
            " | 提示音=\(heardCue ? "听到" : "未标记") 人声=\(heardVoice ? "听到" : "未标记")" +
            " 对方听到我=\(heardUplink ? "听到" : "未标记")"
        results.append(line)
        log?("[通话检测] \(line)")
    }
}

/// 有线投屏恢复判据。健康连接不能仅因画面静止而重启，通话仍有数据时不打断。
enum ProjectionRecovery {
    case healthy, wait, reconnect

    static func check(elapsed: TimeInterval, channelsReady: Bool, unresponsive: Bool,
                      newFrame: Bool, newFeedback: Bool, call: Bool, callPCM: Bool) -> Self {
        if channelsReady && (!unresponsive || newFrame || newFeedback) { return .healthy }
        if call && (elapsed < 10 || callPCM || newFeedback) { return .wait }
        if elapsed < 10 && (newFrame || newFeedback) { return .wait }
        return .reconnect
    }
}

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
    private var lastVideoFrameAt = DispatchTime.now()
    // 1.10.29 (GPT gpt-6.2-astra 定版): 1.10.28 取消周期 IDR 后实车
    // 黑屏——P 帧持续到达时停滞兜底永不触发，车机解码器晚就绪/重连
    // 清参考帧后无重新同步机会。首个实时 IDR 写出后 2 秒补一次，
    // 稳态距上个实时 IDR 写出满 10 秒才请求（旧 1.5 秒约 40 次/分
    // 降到最多 6 次/分，避免打开新 app 卡顿）；缓存补发不计时。
    private var streamingSince = DispatchTime.now()
    private var lastLiveIDRWriteAt: DispatchTime?
    private var startupKeyframeDueAt: DispatchTime?
    private var lastStallKeyframeRequest = DispatchTime(uptimeNanoseconds: 0)
    private var lastPeriodicKeyframeRequest = DispatchTime(uptimeNanoseconds: 0)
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
    /// 1.8.3 自动会话层判定信号（只通知，不改握手帧与时序）。
    var onHandshakeEvent: ((Int) -> Void)?
    var onTouches: (([TouchPoint]) -> Void)?
    var onControl: ((CarPlayControl) -> Void)?
    var onKeyframeRequest: ((String) -> Void)?
    /// 车机麦克风上行（ch5 0x58001）。
    var onCarMicPCM: ((Data, Int, Int) -> Void)?
    /// Owner-queue delayed execution (session is queue-confined); set by both owners.
    var scheduleAfter: ((TimeInterval, @escaping () -> Void) -> Void)?
    // 会话层因素（applyConcreteSessionLayerFactors 写入）：OpenXPlay
    // 层开原序批+触发兜底；百度层走百度批序，其余层 type 表+旧批序。
    // 内帧第二字段是 type 不是 stamp（百度/OpenXPlay/Crelay 三家
    // 一致：MATCH=2、主动帧=3，例外表见 send）。
    private var oxOrderOn: Bool { UserDefaults.standard.bool(forKey: "duylLayerOXOrder") }
    private var oxTriggerOn: Bool { UserDefaults.standard.bool(forKey: "duylLayerOXTrigger") }
    private var oxTick65642Sent = false
    private var oxTick65611Sent = false
    /// 百度会话层（当前实际层=0）走百度批序；OpenXPlay/Crelay 层
    /// 走 type 表+旧批序。type 写法本身三层一致，不再可选。
    private var baiduLayer: Bool {
        UserDefaults.standard.integer(forKey: "duylSessionLayerCurrent") == 0
    }
    // 1.7.1 (after-hit.md): 98307/98343 fallback FG+MODULE once per
    // handshake round; heartbeat start logged once (per-frame exempt).
    private var huInfoFallbackSent = false
    // 1.7.2 (v171-log.md): statistic chain + DATA_SUBSCRIBE answer,
    // once per handshake round (anti-amplification).
    private var statisticChainSent = false
    private var dataSubscribeAnswered = false
    private var heartbeatLogged = false
    // 对照 OpenXPlay-Stream CarlifeAudio.kt：每条通道只允许一条流持有。
    private typealias AudioLane = CarLifeAudioStream.Lane
    private final class OpenAudio {
        let stream: CarLifeAudioStream
        var lastSound: TimeInterval
        var silenceDeadline: TimeInterval { lastSound + (stream.lane == .prompt ? 0.8 : 2) }
        var bytes = 0
        init(_ stream: CarLifeAudioStream, now: TimeInterval) {
            self.stream = stream
            lastSound = now
        }
    }
    private var openAudio: [AudioLane: OpenAudio] = [:]
    private var liveCall: CarLifeAudioStream?
    private var mainAudio: CarLifeAudioStream?
    private var lastCallEndedAt: TimeInterval?
    private var callBeganAt = 0.0
    private var callFirstMicCount = 0
    private var callLastMicAt: TimeInterval?
    private var callLongestGap = 0.0
    private var callDownBytes = 0
    private var callDownPeak = 0
    private var comparedLanes = false
    private var lastCallSummary = ""
    private var pendingProbe: (id: UUID, update: (CallProbeStatus) -> Void)?
    private var callProbe: CallProbe?
    private var manualChecks: [CallProbeCheck: Bool] = [:]
    private var lastCallProbeBaseReport = ""
    var audioTime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var musicHeld = false
    private var audioDropped = 0
    private var lastHeartbeatAt: DispatchTime?
    // 1.10.8 (三方分析定版): MODULE_STATUS is only the navi
    // module table 1..6 with 4/5 = 0. The car mic lane opens
    // via ch1 65572 / closes via 65571 around the uplink
    // window; sustained VR=1 (1.10.6) pinned the cluster in
    // VR-listening, resend/rotation never opened ch5.
    private var carMicOpen = false
    private let wired: Bool
    private var streamMic = false
    // build 464：电话通知独立于麦克风和 VR，不能用是否开麦代替接听状态。
    enum PhoneState: Int64 {
        case idle = 0, incoming = 1, dialing = 2, connected = 3
        var event: Int? {
            switch self {
            case .idle: 65558
            case .incoming: 65559
            case .dialing: 65557
            case .connected: nil
            }
        }
    }
    private var phoneState: PhoneState = .idle
    private var notifiedPhoneState: PhoneState = .idle
    private var sentPhoneEvent: PhoneState?
    private var phoneNoticeReady = false
    private var phoneNotificationsEnabled = false
    private var phoneCallKitObserved = false
    // 微信来电常不发布 CallKit；无系统状态时沿用 1.10.26 的电话双帧。
    private var phoneActivityActive = false
    private var legacyPhoneActive = false
    private var legacyPhoneNotified: Int64?
    private var carMicFallbackA = false
    private var phoneTimeline: [String] = []
    private var ringingBytes = 0, ringingPeak = 0
    /// 1.10.24: call lifecycle independent of mic lane/VR.
    private var callStateActive = false
    private var plan2CallActive = false  // 1.10.36 方案2通话态(不依赖callSchemeA)
    // 1.10.14: scheme snapshot at session creation (immutable
    // during handshake): 0=A 双席 type0, 1=B 谷歌 VR窗口.
    private let carMicScheme: Int = UserDefaults.standard.object(forKey: "duylCarMicScheme") as? Int == 0 ? 0 : 1  // 1.10.15 默认 B（实测命中）
    private var carMicFramesSeen = 0
    // Crelay 会话层等 CarPlay 推流后再答 MATCH：streamReady = 首帧
    // 已到；pendingHandshake 挂起握手直到推流到达。
    private var streamReady = false
    private var pendingHandshake: (() -> Void)?
    private var pendingWaits = 0
    init(peer: String, width: Int, height: Int, maxFPS: Int, wired: Bool = false) {
        self.wired = wired
        self.peer = peer; self.width = width; self.height = height; self.maxFPS = maxFPS; fps = maxFPS
    }

    func attach(_ link: CarLifeLink) {
        if channels[link.channel] != nil, (3...5).contains(link.channel) {
            finishProbe("音频链路更换", restore: true)
        }
        // 新链路没有接收过旧 INIT，既不续发数据，也不向它补发旧 END。
        if let lane = AudioLane(rawValue: link.channel) { openAudio[lane] = nil }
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
        // ch5 双向复用：下行 INIT / PCM / END 及未知命令均不是麦克风数据。
        if message.channel == 5 {
            guard authenticated, message.id == 0x58001, !message.payload.isEmpty,
                  message.payload.count.isMultiple(of: 2) else { return }
            noteCarMicFrame(message)
            if liveCall != nil {
                let now = audioTime()
                callLongestGap = max(callLongestGap, now - (callLastMicAt ?? callBeganAt))
                callLastMicAt = now
            }
            callProbe?.micFrames += 1
            onCarMicPCM?(message.payload, message.channel, message.id)
            return
        }
        // 1.8.3: notify auto session-layer judge (98305 arrival/repeat,
        // 98313 stream request); handshake handling below unchanged.
        if message.id == 98305 || message.id == 98313 {
            onHandshakeEvent?(message.id)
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
                    break
                }
                let major = (try? proto())?.number(1) ?? 0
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
                phoneNoticeReady = false
                notifiedPhoneState = .idle; sentPhoneEvent = nil
                phoneActivityActive = false; legacyPhoneActive = false; legacyPhoneNotified = nil
                lastLiveIDRWriteAt = nil; startupKeyframeDueAt = nil
                finishProbe("车机重新握手", restore: false)
                openAudio.removeAll(); musicHeld = false
                lastHeartbeatAt = nil
                log?(CWL("车机重复发送协议版本 {1}，幂等重答全批 MATCH+MD_INFO+FOREGROUND", [String(describing: major)]))
                sendBatch(match: CarLifeProtoWriter().number(1, 1).data)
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
            // MATCH 单字段 matchStatus=1（08 01）；车机 stamp 只记录
            // 不回显（内帧第二字段写 type，见 send）。
            log?(CWL("车机版本帧 stamp=0x{1}", [String(message.stamp, radix: 16)]))
            // Crelay 会话层：等 CarPlay 推流后再答 MATCH（推流未到
            // 先挂起，车机重发 98305 只计数不答）。
            if UserDefaults.standard.bool(forKey: "duylLayerWaitStream"), !streamReady {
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
            sendDevice()
            if !huInfoFallbackSent {
                huInfoFallbackSent = true
                send(1, 65563)
                if let scheduleAfter { scheduleAfter(0.5) { [weak self] in self?.sendModuleStatus(force: true) } }
                else { sendModuleStatus(force: true) }
                log?(CWL("98307 兜底重发 FOREGROUND+MODULE 一次"))
            }
        case 98343, 98344, 98316, 98345:
            if message.id == 98344, authenticated, let status = try? proto(),
               status.number(1) == 4, let value = status.number(2) {
                log?("[车机语音] 模块4=\(value) 麦请求=\(carMicOpen) 累计回传=\(carMicFramesSeen) 电话流=\(liveCall != nil)")
            }
            // 仅模块 3 是音乐焦点；模块 4 的语音状态不得暂停或恢复音乐。
            if message.id == 98344, authenticated, let status = try? proto(),
               status.number(1) == 3, let value = status.number(2) {
                if value == 0 {
                    // 通话 END 后车机会迟到上报一次 module3=0；此时
                    // 已没有电话占用，不能把刚重建的音乐再次暂停。
                    let callJustEnded = lastCallEndedAt.map { audioTime() - $0 < 3 } ?? false
                    if liveCall == nil && callJustEnded {
                        log?("[音频] 忽略通话结束后的迟到音乐失焦")
                    } else if openAudio[.music]?.stream.role == .media {
                        musicHeld = true
                        endAudio(.music, reason: "车机失去音乐焦点")
                        onControl?(.pause)
                    }
                } else if musicHeld {
                    // 1.11.12：焦点恢复走挂断接回音道全套并复核，
                    // 不再只补一次 play（实测媒体流 31–35 秒才重开）。
                    restoreMusicAfterCall(reason: "车机恢复音乐焦点")
                }
            }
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
                // 1.8.7: send the real feature flags (same list as the
                // 98380 auth path) instead of an empty 65617, so the
                // head unit sees declared capabilities on legacy too.
                let flags: [(String, Int64)] = [("AAC_SUPPORT", 0), ("CONTENT_ENCRYPTION", 0), ("CONNECT_TYPE", 5)]
                var fw = CarLifeProtoWriter().number(1, Int64(flags.count))
                for (key, value) in flags { fw = fw.bytes(2, CarLifeProtoWriter().text(1, key).number(2, value).data) }
                send(1, 65617, fw.data)
                send(1, 65585)
                log?(CWL("统计链默认：65611+65617特性标志+65585空载荷（本轮一次）"))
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
            if oxTriggerOn { send(1, 65617); log?(CWL("OpenXPlay会话层：feature_config 空载荷")) }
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
            phoneNoticeReady = true
            flushPhoneNotice()
            flushLegacyPhoneNotice()
            streamingSince = .now(); lastVideoFrameAt = .now()
            lastLiveIDRWriteAt = nil; startupKeyframeDueAt = nil
            lastStallKeyframeRequest = DispatchTime(uptimeNanoseconds: 0)
            onState?(CWL("CarLife：车机已请求画面，正在等待关键帧"))
            if let cached = cachedKeyframe {
                cachedKeyframe = nil
                log?(CWL("补发握手前缓存的关键帧"))
                video(picture: cached.picture, keyframe: true, parameterSets: cached.parameterSets, live: false)
            }
            requestKeyframe(CWL("车机请求画面"))
        case 98314:
            streaming = false; startupKeyframeDueAt = nil
            releaseTouches()
            onState?(CWL("CarLife：车机暂停了画面"))
        case 98389:
            if let code = try? proto().text(1) { log?(CWL("车机状态码 {1}", [String(describing: code.prefix(40))])) }
        case 425985, 425998:
            guard authenticated else { break }
            do { try touch(message.payload, raw: message.id == 425998) }
            catch { log?(CWL("忽略无效触控数据")) }
        case 425992:
            // 百度 CarlifeCarHardKeyCode (0x68008, ch6): required int32
            // keycode = 1, Baidu KEYCODE_* table (not Android). Always log arrival
            // (1.8.7): real-car logs must show whether the head unit
            // sends hard keys at all, which code, and what it mapped to.
            guard let code = try? proto().number(1) else {
                log?(CWL("车机硬键 425992 载荷解析失败 len={1} 前32字节={2}",
                         [String(message.payload.count),
                          message.payload.prefix(32).map { String(format: "%02x", $0) }.joined()]))
                break
            }
            let control = Self.control(forKey: code)
            log?(CWL("车机硬键：键码 {1}（{2}）→ {3} authenticated={4}",
                     [String(describing: code), Self.keyName(forKey: code),
                      control?.title ?? CWL("未映射（仅记录）"),
                      String(describing: authenticated)]))
            if authenticated, let control {
                let playingMusic = openAudio[.music]?.stream.role == .media
                if code == 31 {
                    musicHeld = false
                    if playingMusic { break }
                }
                if code == 32, !playingMusic { break }
                onControl?(control)
            }
        case 0x24, 0x50002, 0x50003, 0x50004, 0x50006, 0x58001:
            break // 非 ch5 不作为车机麦克风上行。
        case 0x26:
            // Small-id module-status space: reply supported only
            // (OpenXPlay replyWithSupportedModule).
            log?("车机模块状态查询 0x26 len=\(message.payload.count) payload=" +
                 message.payload.prefix(32).map { String(format: "%02x", $0) }.joined() +
                 "，应答 MODULE_STATUS（supported，模块表 1..6，4/5=0）")
            sendModuleStatus(force: true)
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

    /// 握手批：MATCH 单字段 matchStatus=1（08 01），stamp 不回显
    /// （第二字段由 send 写 type）。批序按会话层分三路，见 sendBatch。
    private func sendManualHandshake(stamp huStamp: Int) {
        _ = huStamp
        sendBatch(match: CarLifeProtoWriter().number(1, 1).data)
        onState?(CWL("CarLife：车机 {1} 已连接，正在认证", [String(describing: peer)]))
    }

    /// Whole handshake batch, per session layer:
    /// - 百度层：MATCH(type2) → MD_INFO(type3) → FOREGROUND 65563
    ///   (type3 空载荷) 立即发，MODULE_STATUS +500 ms（百度官方
    ///   doAfterConnectedAndProtocolMatched；1.7.0 漏 FG 卡 100%）。
    /// - OpenXPlay 层：同序 MATCH → MD_INFO → FOREGROUND，无
    ///   SCREEN_ON，MODULE +500 ms 八模块动态载荷。
    /// - Crelay 层：旧批序 MATCH → FOREGROUND → SCREEN_ON →
    ///   MD_INFO，MODULE_STATUS +500 ms。
    /// 三层 type 写法一致（send 内例外表），区别只在批序与因素。
    private func sendBatch(match: Data) {
        if baiduLayer {
            huInfoFallbackSent = false
            send(1, 65538, match)
            sendDevice()
            send(1, 65563)
            if !authenticated, profile == .legacy { established(reason: CWL("FOREGROUND已发")) }
            let finishBaidu: () -> Void = { [weak self] in self?.sendModuleStatus(force: true, baiduPayload: true) }
            if let scheduleAfter { scheduleAfter(0.5, finishBaidu) } else { finishBaidu() }
            log?(CWL("百度会话层：MATCH→MD_INFO→FOREGROUND，MODULE+500ms，单缓冲写"))
            return
        }
        if oxOrderOn {
            huInfoFallbackSent = false
            send(1, 65538, match)
            sendDevice()
            send(1, 65563)
            if !authenticated, profile == .legacy { established(reason: CWL("FOREGROUND已发")) }
            let finishOX: () -> Void = { [weak self] in self?.sendModuleStatus(force: true, oxPayload: true) }
            if let scheduleAfter { scheduleAfter(0.5, finishOX) } else { finishOX() }
            log?(CWL("OpenXPlay会话层：MATCH→MD_INFO→FOREGROUND，无SCREEN_ON，模块+500ms八模块动态载荷"))
            return
        }
        send(1, 65538, match)
        send(1, 65563)
        send(1, 65560)
        sendDevice()
        let finish: () -> Void = { [weak self] in self?.sendModuleStatus() }
        if let scheduleAfter { scheduleAfter(0.5, finish) } else { finish() }
        log?(CWL("Crelay会话层：MATCH→FOREGROUND→SCREEN_ON→MD_INFO，MODULE+500ms"))
    }

    private func established(reason: String) {
        authenticated = true
        onState?(CWL("CarLife：已与车机 {1} 建立会话（{2}）", [String(describing: peer), String(describing: reason)]))
    }

    private func sendDevice(stamp: Int = 0) {
        guard !deviceSent else { return }
        let w = CarLifeProtoWriter().text(1, "Android")
            .text(4, Self.brand).text(14, Self.model).text(20, Self.sdk)
            .text(24, UserDefaults.standard.string(forKey: "duylCarLifeCustomVersion") ?? "4.0.0")
        send(1, 65540, w.data, stamp: stamp)
        deviceSent = true
    }

    /// 1.10.8: car mic open/close (三方定版). Uplink SETUP
    /// -> ch1 65572 opens the head-unit mic lane (ch5 PCM
    /// follows); combo end / switch / stop -> 65571 closes.
    /// Silent (no ch5) -> resend the open frame once.
    /// Payload form unconfirmed in Baidu docs: empty payload,
    /// type 3 via send(); log says so plainly.
    /// 1.10.16 call scheme A (助理双帧, OpenXPlay
    /// MyLifePhoneCalls): before opening the mic on a
    /// telephony uplink send 65560 type0 + MODULE_STATUS
    /// single (1,1) (商鞅 8B payload 08 01 12 04 08 01
    /// 10 01); on close 65557 type3 + single (1,0).
    /// Scheme B (谷歌协商) sends neither; negotiation
    /// facts are logged on the uplink instead.
    private func sendCallState(_ state: Int64) {
        if state == 1 { send(1, 65560, wireType: 0) } else { send(1, 65557) }
        let payload = CarLifeProtoWriter().number(1, 1)
            .bytes(2, CarLifeProtoWriter().number(1, 1).number(2, state).data).data
        send(1, 65574, payload)
        log?("通话方案A助理双帧：已发 \(state == 1 ? "65560 type0" : "65557 type3") + MODULE_STATUS单项(1,\(state)) 载荷\(payload.count)B")
    }
    func setPhoneState(_ state: PhoneState) {
        guard wired, active, state != phoneState else { return }
        // 在一次通话开始时锁定设置，避免中途关开关漏发结束或只送半套状态。
        if phoneState == .idle {
            let defaults = UserDefaults.standard
            phoneNotificationsEnabled = (defaults.object(forKey: "duylCallPlan") as? Int ?? 2) == 2 &&
                (defaults.object(forKey: "duylPhoneNotifications") as? Bool ?? false)
        }
        if phoneState == .incoming || phoneState == .dialing {
            let result = "\(phoneState) 等待期非音乐下行写入 \(ringingBytes)B，峰值 \(ringingPeak)"
            phoneTimeline.append(result)
            log?("[电话通知] \(result)")
        }
        ringingBytes = 0; ringingPeak = 0
        phoneState = state
        phoneTimeline.append("CallKit → \(state)")
        if phoneTimeline.count > 16 { phoneTimeline.removeFirst(phoneTimeline.count - 16) }
        log?("[电话通知] CallKit=\(state) 就绪=\(phoneNoticeReady)")
        flushPhoneNotice()
        if state == .idle { restoreMusicAfterCall(reason: "CallKit idle") }
    }

    func setPhoneStateFromCallKit(_ state: PhoneState) {
        if legacyPhoneNotified == 1 {
            legacyPhoneActive = false
            let wasObserved = phoneCallKitObserved
            phoneCallKitObserved = false
            flushLegacyPhoneNotice()
            phoneCallKitObserved = wasObserved
        }
        phoneCallKitObserved = true
        legacyPhoneActive = false
        legacyPhoneNotified = nil
        setPhoneState(state)
    }

    private func flushLegacyPhoneNotice() {
        guard wired, active, authenticated, phoneNoticeReady, !phoneCallKitObserved else { return }
        if legacyPhoneActive, !phoneNotificationsEnabled {
            let defaults = UserDefaults.standard
            phoneNotificationsEnabled = (defaults.object(forKey: "duylCallPlan") as? Int ?? 2) == 2 &&
                (defaults.object(forKey: "duylPhoneNotifications") as? Bool ?? false)
        }
        guard phoneNotificationsEnabled else { return }
        let desired: Int64 = legacyPhoneActive ? 1 : 0
        if desired == 0, legacyPhoneNotified != 1 { return }
        guard legacyPhoneNotified != desired else { return }
        sendCallState(desired)
        legacyPhoneNotified = desired
        log?("[电话通知] 无 CallKit 兜底 \(legacyPhoneActive ? "开始" : "结束")：1.10.26 双帧")
    }

    /// modesChanged 只证明电话资源被手机占用；无 CallKit 时按 1.10.26 触发电话双帧。
    func setPhoneActivity(_ active: Bool) {
        guard wired else { return }
        phoneActivityActive = active
        legacyPhoneActive = phoneActivityActive || liveCall != nil
        if phoneCallKitObserved {
            log?("[电话通知] modesChanged 电话占用=\(active)，CallKit 优先")
        } else {
            flushLegacyPhoneNotice()
            log?("[电话通知] modesChanged 电话占用=\(active)，无 CallKit 走 1.10.26 兜底")
        }
    }

    /// 1.11.12【猜测】蓝牙通话挂断后接回 CarPlay 音道：play HID +
    /// FOREGROUND + 模块表，2/5 秒复核媒体流未重开再补发。
    /// 18:13/18:15 两通挂断后媒体流 31–35 秒才重 SETUP，
    /// 单次 play 不够，用户需手动切回。
    private func restoreMusicAfterCall(reason: String) {
        guard wired, active, authenticated, phoneState == .idle, liveCall == nil else { return }
        musicHeld = false
        onControl?(.play)
        send(1, 65563)
        sendModuleStatus(force: true)
        log?("[音频] 挂断接回 CarPlay 音道（\(reason)）：play+FOREGROUND+模块表")
        for delay in [2.0, 5.0] {
            scheduleAfter?(delay) { [weak self] in
                guard let self, self.active, self.phoneState == .idle,
                      self.liveCall == nil,
                      self.openAudio[.music]?.stream.role != .media else { return }
                self.onControl?(.play)
                self.send(1, 65563)
                self.sendModuleStatus(force: true)
                self.log?("[音频] 挂断接回复核 \(delay)s：媒体流未重开，补发 play+FOREGROUND+模块表")
            }
        }
    }

    private func flushPhoneNotice() {
        guard wired, active, authenticated, phoneNoticeReady, phoneNotificationsEnabled,
              phoneState != notifiedPhoneState || sentPhoneEvent != nil else { return }
        // 来电、外呼、结束先发独立事件。接通只更新模块 1，不发送 SCREEN_ON。
        if let id = phoneState.event, sentPhoneEvent != phoneState {
            guard send(1, id, wireType: 3) else { return }
            sentPhoneEvent = phoneState
        }
        let payload = CarLifeProtoWriter().number(1, 1)
            .bytes(2, CarLifeProtoWriter().number(1, 1).number(2, phoneState.rawValue).data).data
        guard send(1, 65574, payload, wireType: 3) else { return }
        notifiedPhoneState = phoneState
        sentPhoneEvent = nil
        log?("[电话通知] 已写入 \(phoneState) 事件=\(phoneState.event ?? 0) 模块1=\(phoneState.rawValue)")
    }

    func setCarMicOpen(_ open: Bool, isCall: Bool = false, preserveCallState: Bool = false) {
        if callProbe != nil {
            // 一次检测只服务当前通话。旧的看门狗回调不得在检测中重开麦。
            if preserveCallState { return }
            finishProbe("车机麦请求已变更", restore: false)
        }
        let plan2 = (UserDefaults.standard.object(forKey: "duylCallPlan") as? Int ?? 2) == 2
        // 有线方案 2 使用公开 Stream 的请求生命周期。录音请求替换只交接所有者，
        // 不向车机伪造电话开始/结束，也不反复切换语音识别模块。
        if streamMic || (wired && plan2 && open && !carMicOpen && !callStateActive) {
            applyStreamMic(open, isCall: isCall, preserveCallState: preserveCallState)
        } else {
            applyCarMicOpen(open, isCall: isCall, preserveCallState: preserveCallState)
        }
    }

    func setCarMicFallback(meter: CallUplinkMeter?) {
        guard let meter, let activeMeter = liveCall?.uplink,
              wired, activeMeter === meter, !carMicFallbackA,
              streamMic, carMicOpen else { return }
        _ = applyStreamMic(false, isCall: true, preserveCallState: true)
        streamMic = false
        carMicFallbackA = true
        applyCarMicOpen(true, isCall: true, preserveCallState: true)
        log?("[CALL-TX] 自动回退 A 完成：ch3 通话下行未切换")
    }

    @discardableResult
    private func applyStreamMic(_ open: Bool, isCall: Bool, preserveCallState: Bool = false) -> Bool {
        if open {
            let reuse = carMicOpen && streamMic
            guard reuse || (channels[5] != nil && send(1, 65572, wireType: 0)) else {
                log?("[车机麦 B] 开麦失败：检查 ch1/ch5")
                return false
            }
            streamMic = true
            carMicOpen = true
            plan2CallActive = isCall
            log?("[车机麦 B] \(reuse ? "请求交接，保持开麦" : "65572 type0") 通话=\(isCall)")
            return true
        }
        let sent = !carMicOpen || send(1, 65571, wireType: 0)
        carMicOpen = false
        if !preserveCallState {
            streamMic = false; plan2CallActive = false
            if isCall { sendModuleStatus(force: true); log?("[CALL-STATE] 方案B通话收尾：更新模块表 VR=0") }
        }
        log?("[车机麦 B] 关麦 type0 成功=\(sent) 停流恢复=\(preserveCallState)")
        return sent
    }
    private func applyCarMicOpen(_ open: Bool, isCall: Bool, preserveCallState: Bool = false) {
        let callSchemeA = UserDefaults.standard.object(forKey: "duylCallScheme") as? Int != 1
        // 1.10.35 通话方案: 1=1.10.26通话版(默认) 2=OpenXPlay行为规格
        let callPlan2 = (UserDefaults.standard.object(forKey: "duylCallPlan") as? Int ?? 2) == 2
        if open {
            var plan2ProbeCleaned = false
            if callPlan2, isCall { plan2CallActive = true }
            if callPlan2, isCall, carMicOpen, !callStateActive, !preserveCallState {
                // 方案2: call/VR state separation; end speech
                // probe VR first, then independent call open.
                _ = send(1, 65571, wireType: carMicScheme == 0 ? 0 : nil)
                carMicOpen = false
                plan2ProbeCleaned = true
                log?("[CALL-PLAN2] 通话接管清 speech 探针 VR，再独立开麦")
            }
            // 保留方案2通话开麦时的模块表，不改上行开麦帧序。
            if callPlan2, isCall {
                sendModuleStatus(force: true, vrRunning: true)
                log?("[CALL-PLAN2] 通话开麦模块表（模块4=1 MIC=车机）")
            }
            // 1.10.25: revert 1.10.24 VR=0 separation (real-car
            // 2026-12-21: telephony VR=false ch5 1-18 frames then
            // suspect stall, both directions silent; speech
            // VR=true hit peak 1278). Restore 1.10.22 proven
            // sequence: call state + VR=1 window + 65572.
            // OpenXPlay call/VR logical separation does not
            // prove HU physical ch5 supply separation (GPT
            // gpt-6.2-astra). Close still converges VR=0 +
            // callState 0 (dash/volume exit).
            if isCall, callSchemeA || callPlan2, !callStateActive, !(wired && callPlan2) {
                sendCallState(1); callStateActive = true
            }
            // QC: carMicOpen=true does not prove HU still
            // VR=1 (0x26/handshake tables may overwrite VR=0);
            // call open always re-sends VR=1 window.
            // 方案2通话 VR 表已在上方发送，此处不重复；
            // 方案1/非通话 speech 原样。
            if (carMicScheme == 1 || callPlan2), !(callPlan2 && isCall),
               callPlan2 ? !carMicOpen : (isCall || !carMicOpen) {
                sendModuleStatus(force: true, vrRunning: true)
            }
            if carMicOpen {
                let sent = send(1, 65572, wireType: carMicScheme == 0 ? 0 : nil)
                log?("车机麦开麦 65572 重发（通话=\(isCall)）：发送\(sent ? "成功" : "失败（无 ch1 通道）")")
                return
            }
            carMicOpen = true
            let sent = send(1, 65572, wireType: carMicScheme == 0 ? 0 : nil)
            log?("车机麦开麦 65572（通话=\(isCall)，VR=\(callPlan2 || carMicScheme == 1)）：发送\(sent ? "成功" : "失败（无 ch1 通道）")")
            return
        }
        // Close: always converge state even if lane already
        // closed or wasCall was overwritten by speech uplink.
        let wasOpen = carMicOpen
        carMicOpen = false
        if wasOpen { _ = send(1, 65571, wireType: carMicScheme == 0 ? 0 : nil) }
        let hadCallState = callStateActive || plan2CallActive
        if !preserveCallState { plan2CallActive = false }
        if callStateActive, !preserveCallState {
            if callSchemeA || callPlan2 { sendCallState(0) }
            callStateActive = false
        }
        // QC: no spurious VR=0 table during handshake when
        // nothing was open and no call state was pending;
        // recovery close (preserve) sends no table either.
        if carMicScheme == 1 || callPlan2, !preserveCallState, wasOpen || hadCallState {
            sendModuleStatus(force: true)
            log?("[CALL-STATE] 车机麦最终收尾：更新模块表 VR=0")
        }
    }
    /// First ch5 frames logged with header facts (lane detector
    /// evidence: id/len/stamp), then counted silently.
    private func noteCarMicFrame(_ message: CarLifeMessage) {
        carMicFramesSeen += 1
        if carMicFramesSeen <= 3 {
            log?("车机麦 ch5 帧 #\(carMicFramesSeen)：id=\(message.id) (0x\(String(message.id, radix: 16))) len=\(message.payload.count) stamp=\(message.stamp)")
        }
    }
    /// MODULE_STATUS 0x10026: module table 1..6; navigation
    /// (2) and music (3) RUNNING so the head unit forwards
    /// hard keys (1.8.7). VR (4) 只在使用语音时运行；MIC (6)=0 车机麦。
    private func sendModuleStatus(force: Bool = false, oxPayload: Bool = false, vrRunning: Bool = false, baiduPayload: Bool = false) {
        guard active, force || profile != nil else { return }
        _ = oxPayload
        let plan2 = (UserDefaults.standard.object(forKey: "duylCallPlan") as? Int ?? 2) == 2
        // 保留通话重开麦克风的短窗口；真正结束后的查询重发也必须是 VR=0。
        let vrRunning = vrRunning || (!streamMic && (plan2CallActive || (plan2 && carMicOpen)))
        // 1.10.16: Baidu layer restore 1.7.2 (baecce7) table
        // [1,2,3,4,6,8,9] all-zero; 1..6 with 2/3=1 (1.10.8)
        // stalled Baidu handshake (98371 then no 98313).
        // OpenXPlay layer / scheme B untouched.
        let modules: [Int64] = baiduPayload ? [1, 2, 3, 4, 6, 8, 9] : [1, 2, 3, 4, 5, 6]
        var writer = CarLifeProtoWriter().number(1, Int64(modules.count))
        for module in modules {
            let status: Int64 = module == 1 ? notifiedPhoneState.rawValue :
                (baiduPayload ? 0 : ((module == 2 || module == 3 || (vrRunning && module == 4)) ? 1 : 0))
            writer = writer.bytes(2, CarLifeProtoWriter().number(1, module).number(2, status).data)
        }
        send(1, 65574, writer.data)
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

    func video(picture: [Data], keyframe: Bool, parameterSets: [Data], live: Bool = true) {
        guard active else { return }
        if live { lastVideoFrameAt = .now() }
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
        if live, keyframe {
            // 1.10.29: 首个实时 IDR 写出后 2 秒补一次（车机解码器
            // 晚就绪窗口）；期间第二个实时 IDR 到达即取消补帧。
            startupKeyframeDueAt = lastLiveIDRWriteAt == nil ? DispatchTime.now() + 2 : nil
            lastLiveIDRWriteAt = .now()
        }
        framesSent += 1
        if framesSent == 1 {
            onState?(CWL("CarLife：正在向车机 {1} 发送 CarPlay 画面", [String(describing: peer)]))
            log?(CWL("连接成功：首帧已发往车机，车机应显示 CarPlay 画面"))
            onConnected?()
        }
    }

    // MARK: 有线通话检测（只由用户在已接通的电话中显式启动）

    private func manualCheckValues() -> [String: Bool] {
        manualChecks.reduce(into: [String: Bool]()) { result, item in
            result[item.key.rawValue] = item.value
        }
    }

    private func manualCheckLines() -> [String] {
        CallProbeCheck.allCases.map { check in
            let result = manualChecks[check].map { $0 ? "正常" : "异常" } ?? "未记录"
            return "\(check.title)=\(result)"
        }
    }

    private func reportWithManualChecks(_ base: String) -> String {
        ([base, "人工场景检查："] + manualCheckLines()).joined(separator: "\n")
    }

    private func manualCheckSummary() -> String {
        let marked = CallProbeCheck.allCases.compactMap { check -> String? in
            guard let passed = manualChecks[check] else { return nil }
            return "\(check.title)：\(passed ? "正常" : "异常")"
        }
        return marked.isEmpty ? "人工场景尚未记录" : marked.joined(separator: "\n")
    }

    /// 常规通话全程统计，不发送提示音，不切换通道，也不占用检测计数器。
    private func callSummary(_ call: CarLifeAudioStream) -> String {
        let now = audioTime()
        let gap = now - (callLastMicAt ?? callBeganAt)
        let tx = call.uplink?.totals
        let route = comparedLanes ? "包含高级分组对照" : "ch\(call.lane.rawValue) \(call.rate)Hz/\(call.channels)声道"
        return "通话时长 \(Int(now - callBeganAt)) 秒 · \(route)\n" +
            "日常下行写入 \(callDownBytes)B，峰值 \(callDownPeak)\n" +
            "车机麦 ch5 收到 \(carMicFramesSeen - callFirstMicCount) 帧，最长间断 \(Int(max(callLongestGap, gap) * 1000))ms，距末帧 \(Int(gap * 1000))ms\n" +
            "采集 \(tx?.packets ?? 0) 包，有电平 \(tx?.audible ?? 0) 包，补静音 \(tx?.padding ?? 0) 包。统计不代表对方实际听到。"
    }

    private func startCallTest(wait: Bool, update: @escaping (CallProbeStatus) -> Void) {
        let stream = mainAudio.map { "\($0.role.rawValue) ch\($0.lane.rawValue) \($0.rate)Hz/\($0.channels)声道" } ?? "无"
        let ended = lastCallEndedAt.map { "\(Int((audioTime() - $0) * 1000))ms前" } ?? "无"
        let ready = active && authenticated && scheduleAfter != nil && [1, 3, 4, 5].allSatisfy { channels[$0] != nil }
        let detail = "有线就绪=\(ready) type100=\(stream) 电话流=\(liveCall != nil) 上行计数器=\(liveCall?.uplink != nil) 车机麦已请求=\(carMicOpen) 方案2通话态=\(plan2CallActive) 最近电话拆流=\(ended)"
        log?("[通话检测] \(wait ? "点击开始" : "延迟复查") \(detail)")
        func unavailable(_ prompt: String) {
            log?("[通话检测] 未启动：\(prompt)")
            update(CallProbeStatus(prompt: prompt, detail: detail, manualChecks: manualCheckValues(),
                                   observation: "检测未启动 · \(Date())\n\(prompt)\n\(detail)"))
        }
        guard ready else { unavailable("请先连接有线 CarLife，等车机显示画面。"); return }
        guard let call = liveCall, let meter = call.uplink, carMicOpen, plan2CallActive else {
            if wait, let scheduleAfter {
                let request = UUID()
                pendingProbe = (request, update)
                update(CallProbeStatus(prompt: "正在等待 CarPlay 电话流和车机麦，请保持接通，3 秒后自动复查。", detail: detail, manualChecks: manualCheckValues()))
                scheduleAfter(3) { [weak self] in
                    guard let self, self.pendingProbe?.id == request, self.active else { return }
                    self.pendingProbe = nil
                    self.startCallTest(wait: false, update: update)
                }
            } else if liveCall == nil {
                let reason = mainAudio?.role == .voice ? "当前只有语音识别流。" : (lastCallEndedAt == nil ? "有线端未收到电话流。" : "上一条电话流已结束。")
                unavailable(reason + "双方有声也可能走其他音频路径。请查看微信的音频输出并分享报告。")
            } else if liveCall?.uplink == nil {
                unavailable("已有电话下行，但没有上行计数器。请检查麦克风总开关，分享报告。")
            } else if !carMicOpen {
                unavailable("电话流已建立，车机开麦请求尚未生效。请分享报告。")
            } else {
                unavailable("车机麦已请求，但未进入方案 2 通话态。请确认通话方案并分享报告。")
            }
            return
        }
        guard call.automaticWiredCall || (call.lane == .voice && call.rate == 48_000 && call.channels == 1) else {
            unavailable("当前是 ch\(call.lane.rawValue) · \(call.rate)Hz/\(call.channels)声道。请将通话下行选「自动」，重新接通微信语音（48k 单声道）。")
            return
        }
        // 首轮允许先填人工清单；已有上一轮报告时，开始新轮次先丢弃旧结果。
        if !lastCallProbeBaseReport.isEmpty { manualChecks.removeAll() }
        if openAudio[call.lane]?.stream.id == call.id { endAudio(call.lane, reason: "开始检测") }
        if streamMic {
            // 只有明确进入高级 A/B 对照，才临时启用旧 A 组通话控制。
            applyStreamMic(false, isCall: true)
            applyCarMicOpen(true, isCall: true)
        }
        comparedLanes = true
        lastCallProbeBaseReport = ""
        let probe = CallProbe(meter: meter, update: update,
                              manualChecks: { [weak self] in self?.manualCheckValues() ?? [:] })
        callProbe = probe
        beginProbeStep(probe)
    }

    func callTest(_ action: CallProbeAction, update: @escaping (CallProbeStatus) -> Void) {
        switch action {
        case .inspect:
            guard callProbe == nil else { return }
            pendingProbe = nil
            var summary = liveCall.map { callSummary($0) } ?? lastCallSummary
            let prompt = liveCall != nil ? "当前通话实况，未切换音频。" :
                (summary.isEmpty ? "本次连接尚未收到电话流。" : "本次连接最近一次通话已结束。")
            if !phoneTimeline.isEmpty {
                summary += "\n本次连接电话状态（最近记录）：\n" + phoneTimeline.joined(separator: "\n")
            } else if wired {
                summary += "\n本次连接尚未收到系统 CallKit 通话状态。"
            }
            log?("[通话实况] \(prompt) \(summary)")
            update(CallProbeStatus(prompt: prompt, detail: summary, manualChecks: manualCheckValues(),
                                   observation: "\(Date()) \(prompt)\n\(summary)"))
        case .resetChecks:
            guard callProbe == nil else { return }
            pendingProbe = nil
            manualChecks.removeAll()
            lastCallProbeBaseReport = ""
            update(CallProbeStatus(prompt: "人工场景已清空，请按清单逐项测试并记录。",
                                   detail: manualCheckSummary(), manualChecks: manualCheckValues()))
        case .start:
            guard callProbe == nil else { return }
            pendingProbe = nil
            startCallTest(wait: true, update: update)
        case .heard(let step, let voice):
            guard let probe = callProbe, probe.source.id == step else { return }
            if voice { probe.heardVoice.toggle() } else { probe.heardCue.toggle() }
            probe.show(elapsed: min(CallProbe.seconds, Int(audioTime() - probe.started)),
                       waitingForSubmit: probe.waitingForSubmit)
        case .mark(let step, let mark):
            guard let probe = callProbe, probe.source.id == step else { return }
            switch mark {
            case .cue: probe.heardCue.toggle()
            case .voice: probe.heardVoice.toggle()
            case .uplink: probe.heardUplink.toggle()
            }
            probe.show(elapsed: min(CallProbe.seconds, Int(audioTime() - probe.started)),
                       waitingForSubmit: probe.waitingForSubmit)
        case .submit(let step):
            guard let probe = callProbe, probe.source.id == step, probe.waitingForSubmit else { return }
            probe.finishStep(partial: false, log: log)
            if openAudio[probe.source.lane]?.stream.id == step {
                endAudio(probe.source.lane, reason: "提交检测组")
            }
            if probe.index + 1 == CallProbe.lanes.count {
                finishProbe("检测完成", restore: true)
            } else {
                probe.index += 1
                beginProbeStep(probe)
            }
        case .check(let check, let passed):
            manualChecks[check] = passed
            let values = manualCheckValues()
            if let probe = callProbe {
                probe.show(elapsed: min(CallProbe.seconds, Int(audioTime() - probe.started)),
                           waitingForSubmit: probe.waitingForSubmit)
            } else {
                let report = lastCallProbeBaseReport.isEmpty ? "" : reportWithManualChecks(lastCallProbeBaseReport)
                update(CallProbeStatus(prompt: "已记录：\(check.title) = \(passed ? "正常" : "异常")",
                                       detail: manualCheckSummary(), report: report,
                                       manualChecks: values))
            }
        case .stop:
            pendingProbe = nil
            finishProbe("手动停止", restore: true)
        }
    }

    private func beginProbeStep(_ probe: CallProbe) {
        let lane = CallProbe.lanes[probe.index]
        probe.source = CarLifeAudioStream(type: 100, audioType: "telephony", rate: 48_000,
                                         channels: 1, plan: 2, overrideChannel: lane)
        probe.received = 0; probe.peak = 0; probe.written = 0; probe.micFrames = 0; probe.cueBytes = 0
        probe.speechStart = nil
        probe.heardCue = false; probe.heardVoice = false; probe.heardUplink = false
        probe.waitingForSubmit = false
        _ = probe.meter.snapshot(reset: true, alternateMic: probe.relayMic)
        probe.started = audioTime()
        log?("[通话检测] \(probe.title) 开始")
        if probe.index == 3 {
            // B 组对照公开 CarlifeSession.setMicrophone / CarlifeFraming.encode：
            // 先退出旧通话及 VR 状态，再单发 type 0 的开麦；不改握手和其他控制帧。
            applyCarMicOpen(false, isCall: true)
            let opened = wired ? applyStreamMic(true, isCall: true) : send(1, 65572, wireType: 0)
            guard opened else {
                finishProbe("B 组开麦发送失败", restore: true)
                return
            }
        }
        let step = probe.source.id
        scheduleAfter?(0.25) { [weak self] in
            guard let self, let current = self.callProbe, current.source.id == step,
                  self.audioTime() - current.started < 1 else { return }
            let cue = CallProbe.cue(channels: current.source.channels)
            current.cueBytes = self.audioPacket(current.source, cue, peak: 1800)
        }
        probeTick(step)
    }

    private func probeTick(_ step: UUID) {
        guard let probe = callProbe, probe.source.id == step else { return }
        let elapsed = audioTime() - probe.started
        if elapsed < Double(CallProbe.seconds) {
            if elapsed >= 5, probe.speechStart == nil { probe.speechStart = probe.meter.snapshot() }
            probe.show(elapsed: Int(elapsed))
            scheduleAfter?(max(0.05, floor(elapsed) + 1 - elapsed)) { [weak self] in self?.probeTick(step) }
            return
        }
        guard !probe.waitingForSubmit else { return }
        probe.waitingForSubmit = true
        probe.show(elapsed: CallProbe.seconds, waitingForSubmit: true)
    }

    private func finishProbe(_ reason: String, restore: Bool, linkClosed: Bool = false) {
        guard let probe = callProbe else { return }
        callProbe = nil
        if probe.results.count == probe.index { probe.finishStep(partial: true, log: log) }
        _ = probe.meter.snapshot(stop: true, alternateMic: (wired || probe.relayMic) && (!restore || linkClosed))
        if !linkClosed {
            if openAudio[probe.source.lane]?.stream.id == probe.source.id {
                endAudio(probe.source.lane, reason: reason)
            }
            if wired {
                // A 组中途退出也要退掉临时电话/VR 状态。B 组结束直接交接，绝不切回 A。
                if !probe.relayMic { applyCarMicOpen(false, isCall: true) }
                if restore, liveCall != nil {
                    applyStreamMic(true, isCall: true)
                } else if streamMic {
                    applyStreamMic(false, isCall: true)
                }
            } else if probe.relayMic {
                _ = send(1, 65571, wireType: 0)
                if restore, liveCall != nil { applyCarMicOpen(true, isCall: true) }
            }
        }
        let info = "A：旧通话控制；B：公开开关麦帧（仅 type 0，有线方案 2 日常路径）。ch5 单声道，ch3/ch4 双声道，均为 48kHz。\n有电平包：编码前峰值 ≥256/32768 的 20ms 采集包。送车机是写入统计，不代表扬声器出声。"
        let baseReport = (["DuylCarPlay · 有线通话检测 · \(Date())", reason, info] + probe.results).joined(separator: "\n")
        lastCallProbeBaseReport = baseReport
        let report = reportWithManualChecks(baseReport)
        let prompt = reason == "检测完成" ? "检测完成，请挂断。等 5 秒，看仪表是否退出语音输入、音乐是否恢复。问对方听到了哪几组，再分享报告。" : "\(reason)，已停止。可分享已有数据。"
        probe.update(CallProbeStatus(prompt: prompt, detail: probe.summary.joined(separator: "\n"), report: report,
                                     manualChecks: manualCheckValues()))
        log?("[通话检测] \(reason) · \(probe.results.count) 组记录")
    }

    /// 只在首个有效包开通道；回调和链路都在会话队列上串行处理。
    func audio(_ event: CarLifeAudioEvent) {
        guard active else { return }
        switch event {
        case .started(let stream):
            if stream.type == 100 { mainAudio = stream }
            if stream.role == .media { musicHeld = false }
            if stream.role == .telephony {
                if liveCall?.id != stream.id { finishProbe("通话流已替换", restore: false) }
                carMicFallbackA = false
                // speechRecognition→telephony 在同一连接上会留下旧的
                // ch5 开麦租约。先关再开，确保新电话流拿到新一代车机
                // 麦通道，避免只收到一帧静音后回退到错误的单向路由。
                if wired, streamMic, carMicOpen {
                    _ = applyStreamMic(false, isCall: true, preserveCallState: true)
                    _ = applyStreamMic(true, isCall: true, preserveCallState: true)
                    log?("[CALL-TX] telephony 建流重置 ch5 车机麦租约")
                }
                liveCall = stream
                if !phoneCallKitObserved {
                    legacyPhoneActive = true
                    flushLegacyPhoneNotice()
                }
                callBeganAt = audioTime()
                callFirstMicCount = carMicFramesSeen
                callLastMicAt = nil; callLongestGap = 0
                callDownBytes = 0; callDownPeak = 0; comparedLanes = false
            }
        case .ended(let stream):
            if stream.id == mainAudio?.id { mainAudio = nil }
            if stream.id == liveCall?.id {
                finishProbe("通话流结束", restore: false)
                lastCallSummary = callSummary(stream)
                log?("[通话实况] \(lastCallSummary)")
                lastCallEndedAt = audioTime()
                liveCall = nil
                // 车机可能在通话期间丢失媒体焦点，而恢复通知只会
                // 由车机再次上报 module3=1。电话结束时若本会话曾
                // 主动暂停音乐，立即补播放，避免焦点恢复帧缺失时永久静音。
                if musicHeld {
                    musicHeld = false
                    onControl?(.play)
                    log?("[音频] 通话结束收尾：恢复被通话暂停的音乐")
                }
                if !phoneCallKitObserved {
                    legacyPhoneActive = phoneActivityActive
                    flushLegacyPhoneNotice()
                }
            }
            if openAudio[stream.lane]?.stream.id == stream.id { endAudio(stream.lane, reason: "拆流") }
        case let .pcm(stream, pcm, peak):
            if let probe = callProbe {
                if stream.id == liveCall?.id {
                    // 第一秒留给提示音，之后只转发实际通话。手动 ch3/ch4 与原设置同为双声道。
                    if probe.waitingForSubmit {
                        // 等待人工选择时冻结本组统计，但继续送出真实通话下行。
                        let written = audioPacket(stream, pcm, peak: peak)
                        callDownBytes += written
                        callDownPeak = max(callDownPeak, peak)
                        return
                    }
                    guard audioTime() - probe.started >= 1 else { return }
                    probe.received += 1
                    probe.peak = max(probe.peak, peak)
                    let output: Data
                    if stream.channels == 2 && probe.source.channels == 1 {
                        // 自动有线下行已经展开为双声道，ch5 对照只取一个声道。
                        var mono = Data(capacity: pcm.count / 2)
                        pcm.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                            for i in stride(from: 0, to: bytes.count - 3, by: 4) {
                                mono.append(bytes[i]); mono.append(bytes[i+1])
                            }
                        }
                        output = mono
                    } else if stream.channels == 1 && probe.source.channels == 2 {
                        var stereo = Data(capacity: pcm.count * 2)
                        pcm.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                            for i in stride(from: 0, to: bytes.count - 1, by: 2) {
                                stereo.append(bytes[i]); stereo.append(bytes[i+1])
                                stereo.append(bytes[i]); stereo.append(bytes[i+1])
                            }
                        }
                        output = stereo
                    } else { output = pcm }
                    let written = audioPacket(probe.source, output, peak: peak)
                    probe.written += written
                    return
                }
                if stream.lane == probe.source.lane { return }
            }
            let written = audioPacket(stream, pcm, peak: peak)
            if (phoneState == .incoming || phoneState == .dialing), stream.role != .media {
                ringingBytes += written
                ringingPeak = max(ringingPeak, peak)
            }
            if stream.id == liveCall?.id {
                callDownBytes += written
                callDownPeak = max(callDownPeak, peak)
            }
        }
    }

    @discardableResult
    private func audioPacket(_ stream: CarLifeAudioStream, _ pcm: Data, peak: Int) -> Int {
        // 1.11.12 用户定调：通话走蓝牙，CarPlay 通话音频 mute 不抢道。
        // 电话通知关闭（默认）时 alert/telephony 下行不写车机，
        // 只保留蓝牙 HFP 通话；音乐/导航/Siri 不受影响。
        // alert 含 navigation/prompt，只在通话期 mute 铃声，
        // 平时导航播报照常。
        if !phoneNotificationsEnabled,
           stream.role == .telephony ||
           (stream.role == .alert && (phoneState != .idle || liveCall != nil)) {
            return 0
        }
        guard authenticated,
              (8_000...48_000).contains(stream.rate), (1...2).contains(stream.channels),
              !pcm.isEmpty, pcm.count.isMultiple(of: stream.channels * 2),
              !(stream.role == .media && musicHeld) else { return 0 }
        let lane = stream.lane
        guard let link = channels[lane.rawValue] else { return 0 }
        if link.pendingBytes > 256 * 1024 {
            audioDropped += 1
            if audioDropped == 1 || audioDropped % 100 == 0 {
                log?(CWL("有线音频积压丢帧 ch{1} 累计 {2}（车机读速跟不上）",
                         [String(lane.rawValue), String(audioDropped)]))
            }
            return 0
        }
        let now = audioTime()
        let audible = stream.role == .media || peak > 32
        // 外呼回铃和系统提示可能从极低电平开始。电话/提示流的首包
        // 仍要建立对应 lane，不能因峰值门控把整段回铃丢掉；后续静音
        // 仍由各 lane 的超时收尾。
        let ringing = phoneNotificationsEnabled && (phoneState == .incoming || phoneState == .dialing)
        let opensOnFirstPCM = stream.role == .telephony || stream.role == .alert || stream.role == .other || ringing
        if let current = openAudio[lane], current.stream.id != stream.id {
            // 自动模式不抢同一通道。手动/经典通话与音乐或提示共用 ch3/ch4 时让通话优先。
            guard lane != .voice, (audible || opensOnFirstPCM), current.stream.role != .telephony,
                  stream.role == .telephony || (lane == .music && current.stream.role == .media) ||
                  (ringing && stream.role == .alert && current.stream.role == .other) else { return 0 }
            endAudio(lane, reason: "通话接管")
        }
        if openAudio[lane] == nil {
            guard audible || opensOnFirstPCM else { return 0 }
            let format = CarLifeProtoWriter().number(1, Int64(stream.rate))
                .number(2, Int64(stream.channels)).number(3, 16).data
            guard send(lane.rawValue, lane.messages.start, format) else { return 0 }
            let opened = OpenAudio(stream, now: now)
            openAudio[lane] = opened
            log?("[音频] INIT ch\(lane.rawValue) \(stream.role.rawValue) \(stream.rate)Hz/\(stream.channels)声道")
            if stream.role != .media { checkSilence(opened) }
        }
        guard let current = openAudio[lane] else { return 0 }
        // 双向电话即使无人说话也在持续传包。只在真正停包、拆流或替换时释放其下行。
        if audible || (wired && stream.role == .telephony) ||
            (ringing && (stream.role == .alert || stream.role == .other)) { current.lastSound = now }
        let before = current.bytes
        writeAudio(pcm, to: current)
        let written = current.bytes - before
        if !audible, now >= current.silenceDeadline {
            endAudio(lane, reason: "静音")
        }
        return written
    }

    /// 停包时也要及时收尾。每个打开的通道只有一个待检查任务，不改变心跳周期。
    private func checkSilence(_ current: OpenAudio) {
        let lane = current.stream.lane
        guard openAudio[lane] === current else { return }
        let remaining = current.silenceDeadline - audioTime()
        if remaining <= 0 {
            endAudio(lane, reason: "停包")
        } else {
            scheduleAfter?(remaining) { [weak self, weak current] in
                if let current { self?.checkSilence(current) }
            }
        }
    }

    private func writeAudio(_ pcm: Data, to current: OpenAudio) {
        let stream = current.stream
        let chunkBytes = (stream.rate / 25) * stream.channels * 2 // 每包最多 40 ms，按样本帧对齐
        for offset in stride(from: pcm.startIndex, to: pcm.endIndex, by: chunkBytes) {
            let chunk = pcm.count <= chunkBytes ? pcm : pcm.subdata(in: offset..<min(offset + chunkBytes, pcm.endIndex))
            guard send(stream.lane.rawValue, stream.lane.messages.data, chunk) else { break }
            current.bytes += chunk.count
        }
    }

    private func endAudio(_ lane: AudioLane, reason: String) {
        guard let current = openAudio.removeValue(forKey: lane) else { return }
        let bytes = current.bytes
        // 短提示和短语音不足车机预缓冲时补零，再发 END；音乐不补。
        if lane != .music, bytes < 16_384 {
            writeAudio(Data(count: 16_384 - bytes), to: current)
        }
        let sent = send(lane.rawValue, lane.messages.end)
        log?("[音频] END ch\(lane.rawValue) \(current.stream.role.rawValue) \(reason) PCM=\(bytes) 补零=\(current.bytes - bytes) 发送=\(sent)")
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
        if phoneState != notifiedPhoneState || sentPhoneEvent != nil { flushPhoneNotice() }
        flushLegacyPhoneNotice()
        // MD_INFO goes out in the start batch right after MATCH (1.5.0);
        // tick only handles heartbeat/keyframe refresh.
        let now = DispatchTime.now().uptimeNanoseconds
        // 心跳每 1 秒（OpenXPlay 超时 15000 ms）；0.9x 阈值让每 tick
        // 落一拍，不隔拍（1.7.1）。
        let heartbeatDue = lastHeartbeatAt == nil
            || now - lastHeartbeatAt!.uptimeNanoseconds >= 900_000_000
        if oxTriggerOn {
            // 1.6.4 E tick fallbacks: heartbeat not gated on authenticated;
            // legacy MD +2 s no video -> 65642; current 3 s no challenge
            // -> 65611. Each once per session.
            if heartbeatDue { sendHeartbeat() }
            let age = versionAt.map { Double(now - $0.uptimeNanoseconds) / 1e9 } ?? 0
            if profile == .legacy, deviceSent, !streaming, age >= 2, !oxTick65642Sent {
                oxTick65642Sent = true; send(1, 65642)
                log?(CWL("OpenXPlay会话层：legacy MD后2秒无视频，tick兜底发65642"))
            }
            if profile == .current, !authAnswered, age >= 3, !oxTick65611Sent {
                oxTick65611Sent = true; send(1, 65611, CarLifeProtoWriter().number(1, 1).data)
                log?(CWL("OpenXPlay会话层：current 3秒无挑战，tick兜底发65611"))
            }
        } else if heartbeatDue {
            // 1.7.1 (after-hit.md #2): heartbeat ungated. Baidu
            // packHearBeatMessage sends ch2 131074 body=0 (12B inner
            // header, 2nd field 0) periodically from 98305, without
            // waiting for video negotiation/authenticated; gating it
            // deadlocked (HU never sent 98311, we never heartbeated).
            sendHeartbeat()
        }
        // 1.10.29: 低频 IDR 恢复（GPT 定版）。停滞（无帧≥3 秒）或
        // 首个实时 IDR 缺失≥3 秒走停滞分支（10 秒冷却）；启动补帧
        // 到期请求一次；稳态距上个实时 IDR 写出满 10 秒才请求。
        guard streaming else { return }
        let noInput = now - lastVideoFrameAt.uptimeNanoseconds >= 3_000_000_000
        let noFirstIDR = lastLiveIDRWriteAt == nil
            && now - streamingSince.uptimeNanoseconds >= 3_000_000_000
        if noInput || noFirstIDR {
            if now - lastStallKeyframeRequest.uptimeNanoseconds >= 10_000_000_000,
               requestKeyframe(CWL("视频停滞恢复")) {
                lastStallKeyframeRequest = .now()
                // 已到期的启动补帧被本次停滞请求消费，不重复请求；
                // 未到期的不取消（质检两轮定版）。
                if let due = startupKeyframeDueAt, now >= due.uptimeNanoseconds {
                    startupKeyframeDueAt = nil
                }
            }
        } else if let due = startupKeyframeDueAt, now >= due.uptimeNanoseconds {
            if requestKeyframe(CWL("启动补关键帧")) { startupKeyframeDueAt = nil }
        } else if let idr = lastLiveIDRWriteAt,
                  now - idr.uptimeNanoseconds >= 10_000_000_000,
                  now - lastPeriodicKeyframeRequest.uptimeNanoseconds >= 10_000_000_000 {
            if requestKeyframe(CWL("周期关键帧恢复")) {
                lastPeriodicKeyframeRequest = .now()
            }
        }
    }

    /// 1.10.29: 所有关键帧请求共用 2 秒全局冷却，返回是否真发。
    @discardableResult
    private func requestKeyframe(_ reason: String?) -> Bool {
        let now = DispatchTime.now()
        guard now.uptimeNanoseconds - lastKeyframeRequest.uptimeNanoseconds >= 2_000_000_000
        else { return false }
        lastKeyframeRequest = now
        onKeyframeRequest?(reason ?? CWL("关键帧恢复"))
        return true
    }

    func transportFailure() -> String? {
        if channels.values.contains(where: \.stalled) { return CWL("车机连接写入超时") }
        if !authenticated, DispatchTime.now().uptimeNanoseconds - createdAt.uptimeNanoseconds >= 30_000_000_000 { return CWL("车机认证超时") }
        return nil
    }

    @discardableResult
    private func send(_ channel: Int, _ id: Int, _ payload: Data = Data(), stamp: Int = 0, wireType: Int? = nil) -> Bool {
        guard active, let link = channels[channel] else { return false }
        // ch1 内帧第二字段是 type 不是 stamp（百度/OpenXPlay/
        // Crelay 三家一致，1.7.0 确证）：MATCH 65538 -> 2，其余
        // 主动控制帧 -> 3；例外 FEATURE_CONFIG 65617 -> 1、
        // AUTHEN_RESULT 65611 -> 2、metadata 65589 -> 0。
        // 媒体通道不动，保留调用方 stamp。
        var wireStamp = stamp
        if channel == 1 {
            switch id {
            case 65538, 65611: wireStamp = 2
            case 65617: wireStamp = 1
            case 65589: wireStamp = 0
            default: wireStamp = 3
            }
            if let wireType { wireStamp = wireType }
        }
        do {
            let message = try crypto.transform(CarLifeMessage(channel: channel, id: id, payload: payload, stamp: wireStamp), encrypt: true)
            if id != 131073, id != 131074, id != 196614, id != 262147, id != 327683 { log?(CWL("发 ch{1} id={2} len={3}", [String(channel), String(id), String(payload.count)])) }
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

    /// Baidu CarLife hard-key names (apollo-DuerOS ServiceTypes.kt
    /// KEYCODE_* table, lines 358-408). NOT Android keycodes: e.g.
    /// 14=BACK, 15=SEEK_SUB, 16=SEEK_ADD, 19=MUTE, 33=VR_START.
    /// Real-car log 2026-12-16: Civic sends 14/15/16.
    static func keyName(forKey code: Int64) -> String {
        switch code {
        case 1: return CWL("主页")
        case 2: return CWL("接听")
        case 3: return CWL("挂断")
        case 4: return CWL("挂断/静音")
        case 5: return CWL("HFP")
        case 6: return CWL("下一项")
        case 7: return CWL("上一项")
        case 8: return CWL("设置")
        case 9: return CWL("媒体")
        case 11: return CWL("导航")
        case 14: return CWL("返回")
        case 15: return CWL("上一曲")
        case 16: return CWL("下一曲")
        case 17: return CWL("音量-")
        case 18: return CWL("音量+")
        case 19: return CWL("静音")
        case 20: return CWL("选择/确认")
        case 21: return CWL("左")
        case 22: return CWL("右")
        case 23: return CWL("上")
        case 24: return CWL("下")
        case 29: return CWL("电话")
        case 30: return CWL("主页")
        case 31: return CWL("播放")
        case 32: return CWL("停止")
        case 33: return CWL("语音/Siri")
        case 34: return CWL("语音结束")
        default: return CWL("未映射")
        }
    }

    /// Baidu CarLife KEYCODE_* mapping; volume (17/18) is handled by the
    /// head unit locally (real-car verified) and stays record-only.
    private static func control(forKey code: Int64) -> CarPlayControl? {
        switch code {
        case 1, 30: .home
        case 14: .back
        case 7, 21, 23: .knobPrevious
        case 6, 22, 24: .knobNext
        case 20: .select
        case 31: .play
        case 32: .pause
        case 16: .next
        case 15: .previous
        case 33: .siri
        case 2, 3: .hookSwitch
        default: nil
        }
    }

    func close(reason: String, linkClosed: Bool = false) {
        guard active else { return }
        finishProbe("车机连接结束", restore: false, linkClosed: linkClosed)
        if streamMic && !linkClosed { applyStreamMic(false, isCall: plan2CallActive) }
        pendingProbe?.update(CallProbeStatus(prompt: "等待期间车机连接已结束，请分享报告。", manualChecks: manualCheckValues(),
                                             observation: "检测未启动 · \(Date())\n等待期间车机连接结束"))
        pendingProbe = nil
        mainAudio = nil
        liveCall = nil
        if linkClosed {
            openAudio.removeAll()
        } else {
            for lane in AudioLane.allCases { endAudio(lane, reason: "会话结束") }
        }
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
