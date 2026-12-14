// DuylCarPlay: wired USB CarLife output over ExternalAccessory.
//
// The Civic head unit does not join Wi-Fi; Wi-Fi only lets the phone start its local
// CarPlay session. Picture/touch/keys travel over the USB cable as an EA session using
// protocol com.baidu.CarLifeVehicleProtocol, carrying the same CarLife messages the
// wireless output sends over seven TCP ports, multiplexed on one stream.
//
// UNVERIFIED on real hardware (first car test pending). Uncertain points are logged
// verbosely so one car session can pin them down:
//  1. Whether the head unit expects an iAP2/MFiSAP exchange before CarLife frames.
//     We detect an MFiSAP request (33 bytes, first byte 1) and answer it with the
//     bundled identity; anything else is hex-logged and parsed as CarLife.
//  2. EA single-stream framing: assumed identical CarLife framing with the channel
//     inferred from the message id (no extra multiplex header). Inbound parsing tries
//     both 8-byte (command/touch) and 12-byte headers and validates id/length.
import Foundation
import ExternalAccessory

final class WiredCarLifeOutput: NSObject {
    static let protocolName = "com.baidu.CarLifeVehicleProtocol"

    private let queue = DispatchQueue(label: "DuylCarPlay.carlife.wired", qos: .userInitiated)
    private var running = false
    private var generation = UUID()
    private var session: CarLifeSession?
    private let feeder = CarLifeVideoFeeder()
    private var eaSession: EASession?
    private var accessory: EAAccessory?
    private var streamThread: Thread?
    private var timer: DispatchSourceTimer?
    private var videoWidth = 1280, videoHeight = 720, maxFPS = 30
    private var inbound = Data()
    private var outbound: [Data] = []
    private var outboundBytes = 0
    private var firstBytesLogged = false
    private var authAnswered = false
    private var identity: AccessoryIdentity?

    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onTouches: (([TouchPoint]) -> Void)?
    var onControl: ((CarPlayControl) -> Void)?
    var onKeyframeRequest: ((String) -> Void)?

    func start(width: Int, height: Int, fps: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.running = true
            self.videoWidth = width; self.videoHeight = height; self.maxFPS = max(1, min(60, fps))
            self.identity = try? AccessoryIdentityStore.loadFromBundle()
            self.log("CarLife 有线：身份三件套 \(self.identity == nil ? "未加载（MFiSAP 应答不可用）" : "已加载")")
            EAAccessoryManager.shared().registerForLocalNotifications()
            NotificationCenter.default.addObserver(self, selector: #selector(self.accessoryConnected(_:)),
                                                   name: .EAAccessoryDidConnect, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(self.accessoryDisconnected(_:)),
                                                   name: .EAAccessoryDidDisconnect, object: nil)
            let all = EAAccessoryManager.shared().connectedAccessories
            self.log("CarLife 有线：已连接配件 \(all.count) 个：" +
                     all.map { "\($0.name)[\($0.protocolStrings.joined(separator: ","))]" }.joined(separator: "; "))
            if let found = all.first(where: { $0.protocolStrings.contains(Self.protocolName) }) {
                self.open(found)
            } else {
                self.state(CWL("CarLife 有线：等待 USB 连接车机（左前口）"))
            }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.session?.tick() }
            timer.resume(); self.timer = timer
        }
    }

    func append(_ accessUnit: Data, codec: VideoCodec) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.feeder.onLog = { [weak self] in self?.log($0) }
            self.feeder.append(accessUnit, codec: codec, to: self.session)
        }
    }

    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }

    // MARK: Accessory lifecycle

    @objc private func accessoryConnected(_ note: Notification) {
        guard let acc = note.userInfo?[EAAccessoryKey] as? EAAccessory else { return }
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.log("CarLife 有线：配件接入 \(acc.name) 协议=\(acc.protocolStrings.joined(separator: ","))")
            if acc.protocolStrings.contains(Self.protocolName), self.eaSession == nil { self.open(acc) }
        }
    }

    @objc private func accessoryDisconnected(_ note: Notification) {
        guard let acc = note.userInfo?[EAAccessoryKey] as? EAAccessory else { return }
        queue.async { [weak self] in
            guard let self, self.accessory?.connectionID == acc.connectionID else { return }
            self.log("CarLife 有线：配件断开 \(acc.name)")
            self.closeEA(reason: CWL("USB 已断开"))
            if self.running { self.state(CWL("CarLife 有线：等待 USB 连接车机（左前口）")) }
        }
    }

    private func open(_ acc: EAAccessory) {
        guard let ea = EASession(accessory: acc, forProtocol: Self.protocolName) else {
            log("CarLife 有线：EASession 创建失败（协议未声明或配件拒绝）")
            state(CWL("CarLife 有线：USB 会话创建失败，看运行日志"))
            return
        }
        accessory = acc; eaSession = ea
        inbound = Data(); outbound = []; outboundBytes = 0
        firstBytesLogged = false; authAnswered = false
        feeder.reset()
        let session = CarLifeSession(peer: acc.name, width: videoWidth, height: videoHeight, maxFPS: maxFPS)
        session.log = { [weak self] in self?.log("CarLife 有线 \($0)") }
        session.onState = { [weak self] in self?.state($0) }
        session.onTouches = { [weak self] in self?.onTouches?($0) }
        session.onControl = { [weak self] in self?.onControl?($0) }
        session.onKeyframeRequest = { [weak self] in self?.onKeyframeRequest?("CarLife 有线：\($0)") }
        self.session = session
        // One EA stream carries every channel; attach a link per channel sharing the stream.
        for channel in 1...7 { session.attach(EALink(channel: channel, owner: self)) }
        state(CWL("CarLife 有线：USB 已连接，等待车机握手"))
        log("CarLife 有线：EASession 已打开，等待车机首包（若 15 秒无数据，检查车机是否已进百度 CarLife）")
        let run = generation
        let thread = Thread { [weak self] in
            guard let self, let input = ea.inputStream, let output = ea.outputStream else { return }
            input.delegate = self; output.delegate = self
            input.schedule(in: .current, forMode: .default)
            output.schedule(in: .current, forMode: .default)
            input.open(); output.open()
            while self.generation == run, self.eaSession != nil {
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.25))
            }
            input.close(); output.close()
        }
        thread.name = "DuylCarPlay.ea"
        streamThread = thread
        thread.start()
    }

    private func closeEA(reason: String) {
        session?.close(reason: reason); session = nil
        eaSession = nil; accessory = nil; streamThread = nil
        inbound = Data(); outbound = []; outboundBytes = 0
    }

    private func stopOnQueue() {
        generation = UUID(); running = false
        timer?.cancel(); timer = nil
        NotificationCenter.default.removeObserver(self)
        EAAccessoryManager.shared().unregisterForLocalNotifications()
        closeEA(reason: CWL("CarPlay 已停止"))
    }

    // MARK: Stream I/O (delegate callbacks hop to queue)

    fileprivate func enqueue(_ data: Data) {
        // Called on queue via EALink.write.
        outbound.append(data); outboundBytes += data.count
        flush()
    }

    private func flush() {
        guard let output = eaSession?.outputStream, output.hasSpaceAvailable else { return }
        while let head = outbound.first {
            let written = head.withUnsafeBytes { output.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: head.count) }
            if written <= 0 { return }
            outboundBytes -= written
            if written == head.count { outbound.removeFirst() }
            else { outbound[0] = head.dropFirst(written); return }
        }
    }

    private func readAvailable() {
        guard let input = eaSession?.inputStream else { return }
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while input.hasBytesAvailable {
            let count = input.read(&buffer, maxLength: buffer.count)
            if count <= 0 { return }
            inbound.append(contentsOf: buffer.prefix(count))
            if !firstBytesLogged {
                firstBytesLogged = true
                log("CarLife 有线：收到车机首包 \(count) 字节，前64字节=" +
                    inbound.prefix(64).map { String(format: "%02x", $0) }.joined())
            }
            drainInbound()
        }
    }

    private func drainInbound() {
        // MFiSAP request detection before any CarLife frame: 33 bytes, version byte 1,
        // and not a plausible CarLife header. Answer once with the bundled identity.
        if !authAnswered, session?.authenticated != true, inbound.count >= 33, inbound.first == 1,
           Self.plausibleMessage(inbound) == nil {
            authAnswered = true
            if let identity, let response = try? MFiSAP.respond(to: Data(inbound.prefix(33)), identity: identity) {
                log("CarLife 有线：检测到 MFiSAP 请求，已用内置身份应答 \(response.count) 字节")
                inbound.removeFirst(33)
                enqueue(response)
            } else {
                log("CarLife 有线：疑似 MFiSAP 请求但应答失败（身份未加载或格式不符），按 CarLife 帧继续解析")
            }
        }
        while let parsed = Self.plausibleMessage(inbound) {
            guard inbound.count >= parsed.total else { return }
            let frame = Data(inbound.prefix(parsed.total))
            inbound.removeFirst(parsed.total)
            var copy = frame
            do {
                guard let message = try CarLifeFraming.take(from: &copy, channel: parsed.channel) else { return }
                log("CarLife 有线：收 ch\(message.channel) id=\(message.id) len=\(message.payload.count)")
                try session?.receive(message)
            } catch {
                log("CarLife 有线：协议错误 \(error.localizedDescription)，原始帧前64字节=" +
                    frame.prefix(64).map { String(format: "%02x", $0) }.joined())
                closeEA(reason: CWL("协议错误"))
                if running { state(CWL("CarLife 有线：协议错误，看运行日志")) }
                return
            }
        }
        if inbound.count > 1024 * 1024 {
            log("CarLife 有线：入站缓冲 \(inbound.count) 字节无法解析，前64字节=" +
                inbound.prefix(64).map { String(format: "%02x", $0) }.joined())
            inbound = Data()
        }
    }

    /// Guesses header size/channel from a candidate frame. Command (98xxx/65xxx) and
    /// touch/key (425xxx) ids use 8-byte headers on channels 1/6; the rest 12-byte.
    private static func plausibleMessage(_ data: Data) -> (channel: Int, total: Int)? {
        let bytes = [UInt8](data.prefix(12))
        func be32(_ at: Int) -> Int { Int(UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])) }
        if bytes.count >= 8 {
            let length = Int(bytes[0]) << 8 | Int(bytes[1])
            let id = be32(4)
            if (65_000...99_999).contains(id) || (425_000...426_999).contains(id) {
                return (id > 400_000 ? 6 : 1, 8 + length)
            }
        }
        if bytes.count >= 12 {
            let length = be32(0), id = be32(8)
            if length >= 0, length <= 4 * 1024 * 1024, id > 0, id < 1_000_000 {
                return (2, 12 + length)
            }
        }
        return nil
    }

    private func log(_ message: String) { onLog?(message) }
    private func state(_ message: String) {
        onLog?(message)
        DispatchQueue.main.async { [weak self] in self?.onState?(message) }
    }
}

extension WiredCarLifeOutput: StreamDelegate {
    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            switch eventCode {
            case .hasBytesAvailable: self.readAvailable()
            case .hasSpaceAvailable: self.flush()
            case .errorOccurred:
                self.log("CarLife 有线：流错误 \(aStream.streamError?.localizedDescription ?? "?")")
                self.closeEA(reason: CWL("USB 流错误"))
            case .endEncountered:
                self.log("CarLife 有线：流结束")
                self.closeEA(reason: CWL("USB 已断开"))
            default: break
            }
        }
    }
}

/// Per-channel facade over the single EA stream. Writes are raw CarLife frames
/// (no multiplex header) — see framing note at the top of this file.
private final class EALink: CarLifeLink {
    let channel: Int
    private weak var owner: WiredCarLifeOutput?
    private var lastWrite = DispatchTime.now()
    init(channel: Int, owner: WiredCarLifeOutput) { self.channel = channel; self.owner = owner }
    var pendingBytes: Int { 0 } // EA stream backpressure is handled by hasSpaceAvailable.
    var stalled: Bool { false }
    func write(_ data: Data) {
        lastWrite = .now()
        owner?.enqueue(data)
    }
    func close() {}
}
