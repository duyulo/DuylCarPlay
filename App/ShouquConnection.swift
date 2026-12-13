import Darwin
import Foundation

/// 首驱 JPEG 和 SQ H.264 共用连接管理，各自处理握手和视频帧。
final class ShouquConnection: @unchecked Sendable {
    private let condition = NSCondition()
    private let local: String, target: String
    private let ports: ShouquPorts
    private let jpeg5: Bool, pushVideo: Bool
    private var usesSQControl: Bool { videoSize != nil && !pushVideo }
    private var imageSocket: TailingSocket?
    private var imageGeneration = 0
    private var pushSocket: TailingSocket?
    private var mediaSize: (width: Int, height: Int)?
    private let videoSize: (width: Int, height: Int)?
    private let identityProvider: () throws -> TailingIdentity
    private let log: (String) -> Void
    private var resources: [TailingSocket] = []
    private var closed = false
    private var error: Error?
    private var identity: TailingIdentity?
    private var huid: String?
    private var session: TailingSocket?
    private var confirmed = false, viewReady = false, imageReady = false, configReady = false
    private var sequence: UInt32 = 0
    private var pending: Data?, lastFrame: Data?
    private var lastJPEGWrite: TimeInterval?
    private var negotiatedSize: (width: Int, height: Int)?
    private var polls = 0, sent = 0
    private var ping: DispatchSourceTimer?
    private var controlRecovery: UUID?

    init(local: String, target: String, videoSize: (width: Int, height: Int)? = nil, jpeg5: Bool = false, pushVideo: Bool = false, ports: ShouquPorts = ShouquPorts(),
         identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
         log: @escaping (String) -> Void) {
        self.local = local; self.target = target; self.videoSize = videoSize; self.ports = ports
        self.jpeg5 = jpeg5; self.pushVideo = pushVideo
        self.identityProvider = identityProvider; self.log = log
    }
    private func tracked(_ socket: TailingSocket) throws -> TailingSocket {
        condition.lock(); defer { condition.unlock() }
        guard !closed, resources.count < 24 else { socket.close(); throw TailingError.closed }
        resources.append(socket); return socket
    }
    func start() throws -> (Int, Int) {
        do {
            let loaded = try identityProvider()
            condition.lock(); identity = loaded; condition.unlock()
            let channels = pushVideo ? [ports.control, ports.view, ports.media, ports.video] : [ports.control, ports.view, ports.image]
            for port in channels {
                let listener = try tracked(TailingSocket.listening(localIP: local, port: port))
                DispatchQueue.global(qos: .userInitiated).async { [self] in accept(listener, port: port) }
            }
            log("首驱监听已就绪：\(channels.map(String.init).joined(separator: "/"))")
            for attempt in 1...4 {
                do {
                    try probeHandshake()
                    break
                } catch {
                    guard attempt < 4 else { throw error }
                    switch error {
                    case TailingError.timeout: break
                    case TailingError.system(_, let code) where code == ECONNREFUSED || code == ETIMEDOUT: break
                    default: throw error
                    }
                    log("首驱 10930 探测第 \(attempt) 次失败：\(error.localizedDescription)")
                    Thread.sleep(forTimeInterval: 1.2)
                }
            }
            condition.lock(); defer { condition.unlock() }
            let deadline = Date().addingTimeInterval(20)
            while !closed && error == nil && !readyToSend {
                if !condition.wait(until: deadline) {
                    throw TailingError.timeout("首驱握手未完成：控制=\(session != nil) 10711身份=\(viewReady) 视区=\(configReady) 图像=\(imageReady)")
                }
            }
            try checkLocked()
            return (pushVideo ? mediaSize : negotiatedSize) ?? (ShouquProtocol.width, ShouquProtocol.height)
        } catch { close(); throw error }
    }
    private var readyToSend: Bool {
        guard session != nil else { return false }
        if pushVideo { return mediaSize != nil && pushSocket != nil }
        return viewReady && configReady && imageReady
    }
    private func probeHandshake() throws {
        let probe = try tracked(TailingSocket.create())
        defer { release(probe) }
        try probe.connect(localIP: local, remoteIP: target, port: ports.hello, timeout: 4)
        try probe.write(ShouquProtocol.hello)
        let reply = try readControl(probe, timeout: 4)
        guard reply.command == 0x70000011,
              (try TailingProtocol.object(reply.payload)["status"] as? Bool) == true else {
            throw TailingError.protocolFailure(CWL("首驱仪表未接受 hello，请确认热点和投屏页面。"))
        }
        log("首驱 hello 已确认，等待仪表反向连接")
    }
    private func accept(_ listener: TailingSocket, port: UInt16) {
        do {
            while true {
                let socket = try tracked(listener.accept(remoteIP: target))
                log("首驱仪表回连 TCP\(port)")
                if port == ports.image {
                    condition.lock()
                    let previous = imageSocket
                    if videoSize != nil && imageReady {
                        condition.unlock()
                        release(socket)
                        continue
                    }
                    imageGeneration += 1
                    imageSocket = socket
                    if videoSize == nil, pending == nil { pending = lastFrame }
                    imageReady = true
                    condition.broadcast()
                    condition.unlock()
                    previous?.close()
                } else if port == ports.video {
                    condition.lock()
                    let previous = pushSocket
                    pushSocket = socket
                    condition.broadcast()
                    condition.unlock()
                    previous?.close()
                    continue
                }
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    do {
                        if port == ports.control { try control(socket) }
                        else if port == ports.view { try view(socket) }
                        else if port == ports.media { try media(socket) }
                        else { try image(socket) }
                    } catch {
                        if port == ports.image && videoSize == nil {
                            handleJPEGDisconnect(socket, error: error)
                            release(socket)
                            return
                        }
                        if port == ports.control {
                            handleControlDisconnect(socket, error: error)
                        } else {
                            fail(TailingError.channel("首驱 TCP\(port)", error))
                        }
                    }
                    release(socket)
                }
            }
        } catch { fail(error) }
    }
    private func handleJPEGDisconnect(_ socket: TailingSocket, error: Error) {
        condition.lock()
        let current = imageSocket === socket && !closed
        let generation = imageGeneration
        if current { imageSocket = nil; imageReady = false }
        condition.unlock()
        guard current else { return }
        log("首驱 JPEG 图像通道断开，等待重连")
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            self.condition.lock()
            let shouldProbe = !self.closed && self.imageSocket == nil && self.imageGeneration == generation && self.error == nil
            self.condition.unlock()
            guard shouldProbe else { return }
            do { try self.probeHandshake() }
            catch { self.log("首驱 JPEG 重探失败：\(error.localizedDescription)") }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self else { return }
            self.condition.lock()
            if !self.closed && self.imageSocket == nil && self.imageGeneration == generation && self.error == nil {
                self.error = TailingError.channel("首驱 JPEG 图像通道未恢复", error)
                self.condition.broadcast()
            }
            self.condition.unlock()
        }
    }
    private func release(_ socket: TailingSocket) {
        socket.close()
        condition.lock(); resources.removeAll { $0 === socket }; condition.unlock()
    }
    private func nextSequence() -> UInt32 {
        condition.lock(); defer { condition.unlock() }; sequence &+= 1; return sequence
    }
    private func readControl(_ socket: TailingSocket, timeout: TimeInterval, allowIdle: Bool = false) throws -> TailingProtocol.Control {
        var header = true
        let read: (Int) throws -> Data = { count in
            defer { header = false }
            return try socket.readExactly(count, timeout: timeout, waitForFirstByte: header && allowIdle)
        }
        return try usesSQControl ? ShouquProtocol.readSQControl(read) : TailingProtocol.readControl(read)
    }

    private func send(_ socket: TailingSocket, _ command: UInt32, _ object: [String: Any]? = nil, seq: UInt32? = nil) throws {
        let data = try object.map(TailingProtocol.json) ?? Data()
        let sequence = seq ?? nextSequence()
        if usesSQControl {
            try socket.write(ShouquProtocol.sqControl(command, identifier: sequence, payload: data))
        } else {
            try socket.write(TailingProtocol.control(command, identifier: sequence, payload: data))
        }
    }
    private func control(_ socket: TailingSocket) throws {
        var capsSent = false
        while true {
            let request = try readControl(socket, timeout: 15, allowIdle: videoSize != nil)
            switch request.command {
            case 0x10000, 0x10040, 0x70000000:
                try send(socket, request.command &+ 1, seq: request.identifier)
            case 0x10010:
                let object = try TailingProtocol.object(request.payload)
                guard let newHUID = object["HUID"] as? String, !newHUID.isEmpty, newHUID.utf8.count <= 128 else {
                    throw TailingError.protocolFailure(CWL("首驱仪表未提供有效身份。"))
                }
                condition.lock()
                let mismatch = huid != nil && huid != newHUID
                let first = !confirmed; confirmed = true; huid = newHUID
                let identity = self.identity
                condition.broadcast()
                condition.unlock()
                guard !mismatch, let identity else { throw TailingError.protocolFailure(CWL("首驱会话内仪表身份改变。")) }
                if first { try send(socket, 0x70000020, seq: request.identifier) }
                if !capsSent {
                    capsSent = true
                    // Fresh local RSA identity, bound to the actual peer HUID; no captured proof.
                    let caps: [String: Any] = ["bluetoothAddress":"", "pxcVersion":"1.0.2", "bluetoothName":"iPhone",
                        "supportFunctionEx":0, "phoneBrand":"iPhone", "currentHUTime":Int64(Date().timeIntervalSince1970 * 1000),
                        "phoneUUID":identity.phoneID, "supportH264IFrame":true, "token":0, "versionCode":204,
                        "pubkey":try identity.publicKey().base64EncodedString(), "phoneOs":"iOS", "package":ShouquProtocol.package,
                        "supportFunction":128, "phoneModel":"iPhone12,1", "encryptedHUID":try identity.sign(newHUID).base64EncodedString(),
                        "phoneOsVersion":"16.2", "mirrorRequestReconnect":true]
                    try send(socket, 0x10011, caps, seq: request.identifier)
                    log("首驱手机能力已发送（本机RSA身份；兼容性待实车确认）")
                }
            case 0x103e0 where videoSize != nil:
                try send(socket, 0x103e1, seq: request.identifier)
                log("首驱 SQ：SN 校验已应答")
            case 0x10450:
                let now = Date(), ms = Int64(Date().timeIntervalSince1970 * 1000)
                let format = DateFormatter(); format.locale = Locale(identifier:"en_US_POSIX")
                format.timeZone = TimeZone(identifier:"Asia/Shanghai"); format.dateFormat = "dd.MM.yyyy HH:mm:ss:SSS"
                try send(socket, 0x10451, ["currentTimeZone":"Asia/Shanghai", "dateTime":format.string(from:now), "time":ms, "currentTime":ms + 28_800_000], seq:request.identifier)
            case 0x20000:
                try send(socket, 0x20001, seq:request.identifier)
                condition.lock()
                let duplicate = session != nil
                if !duplicate {
                    session = socket
                    if controlRecovery == nil { lastFrame = nil; lastJPEGWrite = nil; pending = nil }
                    controlRecovery = nil
                    condition.broadcast()
                }
                condition.unlock()
                if !duplicate { initializeSession(socket) }
            case 0x80000010, 0x70000001: break
            case 0x20110, 0x201e0: try send(socket, request.command &+ 1, seq:request.identifier)
            default:
                if request.command & 0xffff0000 == 0x20000 { try send(socket, 0x80000010, seq:request.identifier) }
            }
        }
    }
    private func initializeSession(_ socket: TailingSocket) {
        let steps: [(Double, UInt32, [String:Any])] = [(0,0x204c0,["state":0,"msg":""]),
            (0.5,0x20490,["status":0]), (1.3,0x20020,["height":896,"width":414,"mode":2,"displayRotation":0]),
            (1.9,0x20210,["sendPlayEvent":false]), (1.9,0x201e0,["status":true]), (2.9,0x200e0,["type":1])]
        let scheduler = DispatchQueue(label:"CarWithin.shouqu.control")
        for (delay, cmd, body) in steps {
            scheduler.asyncAfter(deadline:.now()+delay) { [self] in
                condition.lock(); let active = !closed && session === socket; condition.unlock()
                guard active else { return }
                do { try send(socket,cmd,body) } catch { handleControlDisconnect(socket, error: error) }
            }
        }
        let timer = DispatchSource.makeTimerSource(queue:scheduler)
        timer.schedule(deadline:.now()+1,repeating:1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            do { try self.send(socket,0x70000000) } catch { self.handleControlDisconnect(socket, error: error) }
        }
        condition.lock()
        guard !closed, session === socket else {
            condition.unlock()
            timer.cancel(); timer.resume()
            return
        }
        ping = timer; timer.resume(); condition.unlock()
    }

    private func handleControlDisconnect(_ socket: TailingSocket, error cause: Error) {
        condition.lock()
        guard !closed, error == nil, session === socket else {
            condition.unlock()
            return
        }
        guard !pushVideo, viewReady, configReady, imageSocket != nil, sent > 0 else {
            error = TailingError.channel("首驱 TCP\(ports.control)", cause)
            condition.broadcast()
            condition.unlock()
            return
        }
        let recovery = UUID()
        let timer = ping
        session = nil
        ping = nil
        controlRecovery = recovery
        condition.broadcast()
        condition.unlock()
        timer?.cancel()
        socket.close()
        log("首驱控制连接断开，保留图像通道并等待仪表回连：\(cause.localizedDescription)")
        probeControlRecovery(recovery, remaining: 3)
    }

    private func probeControlRecovery(_ recovery: UUID, remaining: Int) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.condition.lock()
            let waiting = !self.closed && self.error == nil && self.controlRecovery == recovery
            self.condition.unlock()
            guard waiting else { return }
            guard remaining > 0 else {
                self.log("首驱控制连接未恢复，图像通道继续响应仪表轮询")
                return
            }
            do { try self.probeHandshake() }
            catch { self.log("首驱控制重探失败：\(error.localizedDescription)") }
            self.probeControlRecovery(recovery, remaining: remaining - 1)
        }
    }
    private func view(_ socket: TailingSocket) throws {
        var accepted = false
        while true {
            let request = try TailingProtocol.readAuxiliary { try socket.readExactly($0, timeout:15) }
            guard request.payload.count <= 4096 else { throw TailingError.protocolFailure("首驱10711载荷超出4096字节") }
            switch request.command {
            case 0x10:
                let payload = try ShouquProtocol.viewHandshake(request.payload)
                if pushVideo || jpeg5 {
                    try socket.write(TailingProtocol.auxiliary(0x11, token: request.token, payload: payload))
                    accepted = true
                    condition.lock(); viewReady = true; condition.broadcast(); condition.unlock()
                    continue
                }
                if let size = videoSize {
                    let width = Int(request.payload.uint16LE(0)), height = Int(request.payload.uint16LE(2))
                    let matchesPreset = width == size.width && height == size.height
                    let alternate62 = size.width == 1024 && size.height == 512 && width == 1024 && height == 544
                    guard matchesPreset || alternate62 else {
                        throw TailingError.protocolFailure("首驱 SQ 上报 \(width)×\(height)，当前预设为 \(size.width)×\(size.height)")
                    }
                    try socket.write(TailingProtocol.auxiliary(0x11, token: 0, payload: payload))
                    condition.lock()
                    if let previous = negotiatedSize, previous.width != width || previous.height != height {
                        condition.unlock()
                        throw TailingError.protocolFailure("首驱 SQ 投屏期间仪表尺寸改变")
                    }
                    negotiatedSize = (width, height)
                    viewReady = true
                    condition.broadcast()
                    condition.unlock()
                    accepted = true
                    log("首驱 SQ：仪表尺寸 \(width)×\(height) 已确认")
                    continue
                }
                condition.lock()
                let deadline = Date().addingTimeInterval(4)
                while !closed && error == nil && huid == nil { if !condition.wait(until: deadline) { break } }
                let id = identity; let peer = huid
                condition.unlock()
                guard let id, let peer, request.payload.count >= 376,
                      let signature = Data(base64Encoded:Data(request.payload.dropFirst(32).prefix(344))) else {
                    throw TailingError.protocolFailure(CWL("首驱10711缺少完整的身份回显。"))
                }
                try id.verify(signature,huid:peer)
                try socket.write(TailingProtocol.auxiliary(0x11,token:request.token,payload:payload))
                condition.lock(); viewReady = true; condition.broadcast(); condition.unlock(); accepted = true
                log("首驱10711：0x0010 → 0x0011，身份握手完成（前4字节已原样回显，视区待单独确认）")
            case 0x60:
                guard accepted else { throw TailingError.protocolFailure(CWL("首驱视区配置早于身份握手。")) }
                if jpeg5 {
                    let size = try ShouquProtocol.jpeg5ViewSize(request.payload)
                    condition.lock()
                    if let previous = negotiatedSize, previous != size {
                        condition.unlock()
                        throw TailingError.protocolFailure("首驱 JPEG 会话内视区变化，请重新启动")
                    }
                    negotiatedSize = size
                    condition.unlock()
                } else if videoSize == nil {
                    try ShouquProtocol.validateViewArea(request.payload)
                } else {
                    _ = try TailingProtocol.object(request.payload)
                }
                try socket.write(TailingProtocol.auxiliary(0x61,token:usesSQControl ? 0 : request.token,payload:ShouquProtocol.viewAccepted()))
                condition.lock(); configReady = true; condition.broadcast(); condition.unlock()
                log("首驱10711：视区已确认，等待 \(videoSize == nil ? "JPEG" : "H.264") 轮询")
            case 0x40, 0x70:
                try socket.write(TailingProtocol.auxiliary(request.command &+ 1,token:usesSQControl ? 0 : request.token))
            default: log(String(format:"首驱10711未处理命令0x%04x（%d字节）",request.command,request.payload.count))
            }
        }
    }
    private func media(_ socket: TailingSocket) throws {
        while true {
            var header = true
            let request = try TailingProtocol.readAuxiliary { count in
                defer { header = false }
                return try socket.readExactly(count, timeout: 15, waitForFirstByte: header)
            }
            let response: Data
            switch request.command {
            case 16:
                let size = try ShouquProtocol.pushMediaConfiguration(request.payload)
                response = size.reply
                try socket.write(TailingProtocol.auxiliary(17, token: request.token, payload: response))
                condition.lock()
                if let previous = mediaSize, previous != (size.width, size.height) {
                    condition.unlock()
                    throw TailingError.protocolFailure("首驱推流会话内媒体尺寸改变，请重新启动")
                }
                mediaSize = (size.width, size.height)
                condition.broadcast()
                condition.unlock()
                log("首驱10921：协商 H.264 \(size.width)×\(size.height)")
                continue
            case 48: response = Data([3, 0, 0, 0, 1, 0, 0, 0])
            case 64, 112: response = Data()
            case 96: response = Data("{\"state\":0}".utf8)
            default: continue
            }
            try socket.write(TailingProtocol.auxiliary(request.command + 1, token: request.token, payload: response))
        }
    }
    private func image(_ socket: TailingSocket) throws {
        while true {
            let request = try TailingProtocol.readAuxiliary { try socket.readExactly($0,timeout:15) }
            guard request.command == 0x72, request.payload.isEmpty else { throw TailingError.protocolFailure(CWL("首驱图像轮询报文不正确。")) }
            condition.lock()
            let now = ProcessInfo.processInfo.systemUptime
            var frame: Data?
            if imageSocket === socket && viewReady && configReady && (session != nil || controlRecovery != nil) {
                frame = pending
                if frame == nil, videoSize == nil, let lastJPEGWrite, now - lastJPEGWrite >= 1 {
                    frame = lastFrame
                }
                if frame != nil {
                    pending = nil
                    if videoSize == nil { lastJPEGWrite = now }
                    sent += 1
                    condition.broadcast()
                }
            }
            polls += 1
            let report = polls == 1 || polls % 125 == 0; let count = polls, sentCount = sent
            condition.unlock()
            let reply = try videoSize == nil ? ShouquProtocol.imageResponse(frame) : ShouquProtocol.sqVideoResponse(frame)
            try socket.write(reply)
            if report { log("首驱 \(videoSize == nil ? "JPEG" : "H.264")：轮询\(count)，发送\(sentCount)，最新帧\(frame?.count ?? 0)字节") }
        }
    }
    func send(_ jpeg: Data) throws {
        _ = try ShouquProtocol.imageResponse(jpeg)
        condition.lock(); defer { condition.unlock() }; try checkLocked()
        if lastFrame != jpeg { pending = jpeg; lastFrame = jpeg }
    }
    func waitForVideoSlot() throws {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(5)
        while pending != nil && !closed && error == nil {
            if !condition.wait(until: deadline) { throw TailingError.timeout("等待首驱 SQ 仪表拉帧") }
        }
        try checkLocked()
    }

    func sendVideo(_ frame: Data) throws {
        let packet = try ShouquProtocol.sqVideoResponse(frame)
        if pushVideo {
            let socket: TailingSocket? = try {
                condition.lock()
                defer { condition.unlock() }
                try checkLocked()
                return pushSocket
            }()
            guard let socket else { throw TailingError.closed }
            let start = ProcessInfo.processInfo.systemUptime
            try socket.write(packet)
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            if elapsed >= 40 { log("首驱10920 写入耗时 \(Int(elapsed)) ms，\(frame.count) 字节") }
            return
        }
        condition.lock(); defer { condition.unlock() }; try checkLocked()
        pending = frame
    }

    func checkHealth() throws { condition.lock(); defer { condition.unlock() }; try checkLocked() }
    private func checkLocked() throws { if closed { throw TailingError.closed }; if let error { throw error } }
    private func fail(_ error: Error) {
        condition.lock(); if !closed && self.error == nil { self.error = error }; condition.broadcast(); condition.unlock()
    }
    func close() {
        condition.lock(); guard !closed else { condition.unlock(); return }
        closed = true; let sockets = resources; resources.removeAll(); let timer = ping; ping = nil
        let activeSession = session; session = nil; pending = nil; lastFrame = nil; condition.broadcast(); condition.unlock()
        timer?.cancel()
        if let activeSession {
            let payload = Data("{\"status\":false}".utf8)
            let packet = try? videoSize == nil
                ? TailingProtocol.control(0x201e0, payload: payload)
                : ShouquProtocol.sqControl(0x201e0, identifier: nextSequence(), payload: payload, endingSession: true)
            if let packet { try? activeSession.write(packet, timeout: 0.15) }
        }
        sockets.forEach { $0.close() }
    }
}
