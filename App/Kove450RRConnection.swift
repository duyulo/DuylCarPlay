import Foundation

/// Push-only H.264 session. Never opens 11112 or writes to the control channel.
final class Kove450RRConnection: @unchecked Sendable {
    enum Channel: String { case control, video, handshake, periodic, send, opening }
    static let writeTimeout: TimeInterval = 3
    struct Failure: LocalizedError {
        enum Reason: Equatable {
            case eof, io(Int32), timeout, invalidProtocol, stopCommand, cancelled
            case sourceEnded, configurationChanged, pathUnavailable
        }
        let channel: Channel
        let reason: Reason
        var retryable: Bool {
            switch reason {
            case .eof, .timeout, .pathUnavailable: return true
            case .io(let code):
                return [ECONNRESET, ECONNABORTED, ECONNREFUSED, ETIMEDOUT, EPIPE, ENOTCONN,
                        ENETDOWN, ENETRESET, ENETUNREACH, EHOSTDOWN, EHOSTUNREACH, EADDRNOTAVAIL].contains(code)
            default: return false
            }
        }
        var diagnostic: String { "channel=\(channel.rawValue) reason=\(reason)" }
        var errorDescription: String? {
            switch reason {
            case .sourceEnded: return CWL("CarPlay 视频源已断开，等待重新连接。")
            case .configurationChanged: return CWL("网络或仪表设置已改变，请重新启动 CarPlay。")
            default: return diagnostic
            }
        }
        static func classify(_ error: Error, on channel: Channel) -> Self {
            let reason: Reason
            switch error {
            case TailingError.closed: reason = .eof
            case TailingError.system(_, let code): reason = .io(code)
            case TailingError.timeout: reason = .timeout
            default: reason = .invalidProtocol
            }
            return Self(channel: channel, reason: reason)
        }
    }

    private static let clockOrigin = ContinuousClock.now
    static var elapsed: TimeInterval {
        let parts = clockOrigin.duration(to: .now).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private let condition = NSCondition()
    private var control: TailingSocket?, video: TailingSocket?
    private var closed = false
    private var started = false
    private var failure: Error?
    private var terminal: Failure?
    private var retired = false
    private var openingTimer: DispatchSourceTimer?
    private var openingDeadline: TimeInterval?
    var termination: Failure? { condition.lock(); defer { condition.unlock() }; return terminal }
    private var parameters: Kove450RRProtocol.Parameters?
    private var frames = 0
    private var began = ProcessInfo.processInfo.systemUptime
    private let log: (String) -> Void
    init(log: @escaping (String) -> Void) { self.log = log }

    func start(local: String, target: String, videoPort: UInt16 = 11111, controlPort: UInt16 = 11113, singleAttempt: Bool = false) throws -> (Int, Int) {
        condition.lock()
        guard !started, !closed else {
            condition.unlock()
            throw TailingError.protocolFailure("450RR 连接实例不可重复启动")
        }
        started = true
        condition.unlock()
        var stage = Channel.control
        let limit = singleAttempt ? 1 : 3
        do {
            let c = try connect(local: local, target: target, port: controlPort, isControl: true, limit: limit)
            DispatchQueue.global(qos: .utility).async { [self] in receiveControl(c) }
            stage = .video
            let v = try connect(local: local, target: target, port: videoPort, isControl: false, limit: limit)
            DispatchQueue.global(qos: .utility).async { [self] in receiveVideo(v) }
            stage = .handshake
            try v.write(Kove450RRProtocol.start(), timeout: Self.writeTimeout)
            log("KOVE450RR start 0x04 source=352x640; awaiting captured OK fingerprint")
            condition.lock()
            let deadline = Date().addingTimeInterval(8)
            while !closed && failure == nil && parameters == nil {
                if !condition.wait(until: deadline) { break }
            }
            let ready = parameters, problem = failure, stopped = closed
            condition.unlock()
            if let problem { throw problem }
            if stopped { throw TailingError.closed }
            guard ready != nil else { throw TailingError.timeout("450RR 未返回 OK 参数，请检查仪表互联页面") }
            log("KOVE450RR selected H264 Main@3.0 640x352 fps=30 encoderTarget=2000000 (local policy); per-NAL framing; no application ACK gate")
            DispatchQueue.global(qos: .utility).async { [self] in periodicLoop(v) }
            return (Kove450RRProtocol.width, Kove450RRProtocol.height)
        } catch { fail(error, channel: stage); throw error }
    }

    private func connect(local: String, target: String, port: UInt16, isControl: Bool, limit: Int) throws -> TailingSocket {
        let channel = isControl ? "control" : "video"
        for attempt in 1...limit {
            let socket = try TailingSocket.create()
            condition.lock()
            if closed { condition.unlock(); socket.close(); throw TailingError.closed }
            if isControl { control = socket } else { video = socket }
            condition.unlock()
            do {
                log("KOVE450RR \(channel) TCP port=\(port) attempt=\(attempt)/\(limit)")
                try socket.connect(localIP: local, remoteIP: target, port: port)
                log("KOVE450RR \(channel) connected")
                return socket
            } catch {
                socket.close()
                guard case TailingError.system(_, let code) = error, code == ECONNREFUSED else { throw error }
                if limit == 1 { throw error }
                if attempt == limit {
                    throw TailingError.protocolFailure("450RR 端口 \(port) 拒绝连接，请先退出官方 App 投屏并检查仪表互联页面")
                }
                condition.lock()
                if !closed && failure == nil { _ = condition.wait(until: Date().addingTimeInterval(0.5)) }
                let problem = failure, stopped = closed
                condition.unlock()
                if let problem { throw problem }
                if stopped { throw TailingError.closed }
            }
        }
        throw TailingError.closed
    }

    // Idle is valid for both channels (the capture has >100 s with no video reply).
    // Once a message starts, exact reads have a deadline so a partial header cannot hang.
    private func messageReader(_ socket: TailingSocket) throws -> (Int) throws -> Data {
        var pending = try socket.readExactly(1, timeout: nil)
        return { count in
            if !pending.isEmpty {
                let prefix = pending; pending.removeAll()
                return prefix + (count > 1 ? try socket.readExactly(count - 1, timeout: 5) : Data())
            }
            return try socket.readExactly(count, timeout: 5)
        }
    }

    private func receiveVideo(_ socket: TailingSocket) {
        do {
            while true {
                let reply = try Kove450RRProtocol.read(messageReader(socket))
                switch reply {
                case .parameters(let p):
                    log("KOVE450RR \(p.diagnostic)")
                    try p.validate()
                    condition.lock()
                    let changed = parameters != nil && parameters != p
                    if !closed && !changed { parameters = p; condition.broadcast() }
                    condition.unlock()
                    if changed { throw TailingError.protocolFailure("450RR 参数改变，请重新连接") }
                case .event:
                    log("KOVE450RR video event received (content omitted; no ACK gate)")
                }
            }
        } catch { fail(error, channel: .video) }
    }

    private func receiveControl(_ socket: TailingSocket) {
        do {
            while true {
                let body = try EryaProtocol.readControlBody(messageReader(socket))
                guard let (fun, stop) = try recordControl(body) else { return }
                if stop { close() }
                log("KOVE450RR control event=\(["funSwitch", "mirrorControl", "closeHeart", "active"].contains(fun) ? fun : "omitted")")
                if stop { return }
                // No control replies, vehicle commands, location, identity, or OTA requests.
            }
        } catch { fail(error, channel: .control) }
    }

    // Decide whether this pair owns the command under the same lock as retirement.
    // Only bounded JSON decoding and state publication are inside the lock, never I/O or logs.
    private func recordControl(_ body: Data) throws -> (String, Bool)? {
        condition.lock(); defer { condition.unlock() }
        guard !retired, terminal == nil || terminal?.retryable == true else { return nil }
        let event = try EryaProtocol.decodeControl(body)
        let fun = event["fun"] as? String ?? ""
        let stop = fun == "mirrorControl" && String(describing: event["type"] ?? "") == "0"
        if stop {
            terminal = Failure(channel: .control, reason: .stopCommand)
            failure = TailingError.protocolFailure("450RR 收到 mirrorControl/type=0，已停止本机输出")
            condition.broadcast()
        }
        return (fun, stop)
    }

    func retireForRecovery() throws {
        condition.lock(); defer { condition.unlock() }
        if terminal?.reason == .stopCommand, let failure { throw failure }
        retired = true
    }

    private func periodicLoop(_ socket: TailingSocket) {
        do {
            var count = 0
            while true {
                condition.lock()
                let deadline = Date().addingTimeInterval(2)
                while !closed && failure == nil && Date() < deadline { _ = condition.wait(until: deadline) }
                let stopped = closed || failure != nil
                condition.unlock()
                if stopped { return }
                try socket.write(Kove450RRProtocol.periodic(), timeout: Self.writeTimeout)
                count += 1
                if count == 1 || count % 15 == 0 { log("KOVE450RR periodic 0x06 source=640x352 count=\(count)") }
            }
        } catch { fail(error, channel: .periodic) }
    }

    func checkHealth() throws {
        condition.lock(); defer { condition.unlock() }
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    @discardableResult
    func send(_ annexB: Data, milliseconds: UInt32, requireOpeningPicture: Bool = false, ifCurrent: () -> Bool = { true }) throws -> Bool {
        try checkHealth()
        condition.lock(); let socket = video, ready = parameters != nil; condition.unlock()
        guard ready, let socket else { throw TailingError.protocolFailure("450RR 尚未协商完成") }
        let packet = try Kove450RRProtocol.video(annexB, milliseconds: milliseconds)
        if requireOpeningPicture {
            guard let picture = packet.types.firstIndex(where: { (1...5).contains($0) }),
                  packet.types[picture] == 5, packet.types[..<picture].contains(7),
                  packet.types[..<picture].contains(8) else { return false }
        }
        // Once admitted to the socket writer an AU can already be in flight.
        guard ifCurrent() else { return false }
        condition.lock(); let expiry = openingDeadline; condition.unlock()
        if let expiry, Self.elapsed >= expiry {
            let end = Failure(channel: .opening, reason: .timeout)
            fail(end, channel: .opening, reason: .timeout, onlyWhileOpening: true)
            throw end
        }
        do { try socket.write(packet.wire, timeout: Self.writeTimeout) }
        catch { fail(error, channel: .send); throw error }
        condition.lock()
        frames += 1
        if frames == 1 { began = ProcessInfo.processInfo.systemUptime }
        let count = frames, elapsed = ProcessInfo.processInfo.systemUptime - began
        condition.unlock()
        if count == 1 || count % 150 == 0 {
            let rate = elapsed > 0 ? Double(count - 1) / elapsed : 0
            log("KOVE450RR sent AU=\(count) bytes=\(annexB.count) nals=\(packet.types) tsMs=\(milliseconds) avgFPS=\(String(format: "%.1f", rate))")
        }
        return true
    }

    // The timer owns only this candidate. Expiring a retired timer cannot close a new pair.
    func watchOpening(until deadline: TimeInterval, validate: @escaping () -> Failure.Reason?) {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let reason: Failure.Reason?
            if Self.elapsed >= deadline { reason = .timeout }
            else { reason = validate() }
            if let reason {
                let cause = Failure(channel: .opening, reason: reason)
                self.fail(cause, channel: .opening, reason: reason, onlyWhileOpening: true)
            }
        }
        condition.lock()
        if closed { timer.cancel() } else { openingTimer = timer; openingDeadline = deadline }
        timer.resume()
        condition.unlock()
    }

    func finishOpening() -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard !closed, failure == nil, openingDeadline.map({ Self.elapsed < $0 }) ?? true else { return false }
        openingTimer?.cancel(); openingTimer = nil; openingDeadline = nil
        return true
    }

    private func fail(_ error: Error, channel: Channel, reason: Failure.Reason? = nil, onlyWhileOpening: Bool = false) {
        condition.lock()
        let report = !closed && failure == nil && (!onlyWhileOpening || openingTimer != nil)
        if report {
            terminal = reason.map { Failure(channel: channel, reason: $0) } ?? Failure.classify(error, on: channel)
            failure = error
        }
        condition.broadcast(); condition.unlock()
        if report { log("KOVE450RR \(channel.rawValue) failed: \(error.localizedDescription)"); close() }
    }

    func close() {
        condition.lock()
        guard !closed else { condition.unlock(); return }
        closed = true
        if terminal == nil { terminal = Failure(channel: .opening, reason: .cancelled) }
        openingTimer?.cancel(); openingTimer = nil
        let c = control, v = video; control = nil; video = nil
        condition.broadcast(); condition.unlock()
        // Official capture shows TCP FIN/RST, without an application stop packet.
        // Shutdown also interrupts blocked writes; no waiting for a writer to send 0x05.
        v?.close(); c?.close()
        log("KOVE450RR closed TCP channels")
    }
}
