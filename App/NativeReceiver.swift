import Foundation
import Network
import CoreGraphics

/// All listener/session state is confined to queue. UI callbacks are always main-thread.
final class NativeReceiver {
    private let queue = DispatchQueue(label: "TDSCarKit.receiver")
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var sessions: [UUID: SessionState] = [:]
    /// Access units handed to the main thread but not yet consumed. Over the limit, the local
    /// display skips to the next keyframe instead of dropping arbitrary (dependent) P-frames.
    private var localInFlight = 0
    private var localSkipping = false
    private let maximumLocalInFlight = 12
    private var localVideoEnabled = true

    func setLocalVideoEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            self?.localVideoEnabled = enabled
            if !enabled { self?.localSkipping = false }
        }
    }
    // forceKeyFrame state: throttled sends, resent every second until a keyframe arrives.
    private var keyframeWantedSince: DispatchTime?
    private var keyframeLastSent: DispatchTime?
    private var keyframeAttempts = 0
    private var keyframeReason = ""
    private var touchSlots = TouchSlots(count: CarPlayInfo.touchContacts)
    private var displaySize: (width: Int, height: Int)?
    private var nightMode: Bool?
    private var generation = UUID()
    /// 1.9.9: live media session for head-unit mic feed (queue-confined).
    private weak var currentMedia: CarPlayMediaSession?
    private var channelCheckID = UUID()
    private var projectionCallback: DispatchWorkItem?
    private var lastProjectionFrameAt: TimeInterval?
    private var lastFeedbackAt: TimeInterval?
    private var airPlayIdentity: AirPlayCredentials?
    private let carLife = CarLifeOutput()
    private let wiredCarLife = WiredCarLifeOutput()
    /// When true, the wired EA session is held until openWiredSession()
    /// (iAP2 identification accepted, or the caller's 2 s fallback),
    /// mirroring Crelay's pairing gate before opening the head-unit session.
    var deferWiredStart = false
    private var pendingWiredStart: (width: Int, height: Int, fps: Int)?
    var onCarLifeState: ((String) -> Void)?
    /// Main thread: first CarPlay frame sent to the head unit.
    var onCarLifeConnected: (() -> Void)?
    /// Main thread: wired USB link state (EASession open / closed).
    var onCarLifeUSBState: ((Bool, String?) -> Void)?
    /// 1.9.0: phone-microphone capture state for UI.
    var onMicrophoneState: ((Bool, String) -> Void)?
    /// Main thread: 98305/98313 handshake signals for auto session layer.
    var onCarLifeHandshakeEvent: ((Int) -> Void)?
    /// Main thread: the CarPlay car button was tapped (requestUI).
    var onCarUIRequested: (() -> Void)?
    // NetService must be published/stopped on a thread with a run loop (main).
    private var discoveryService: NetService?
    var onLog: ((String) -> Void)?
    var onListening: ((UInt16) -> Void)?
    var onControlVerified: (() -> Void)?
    var onVideo: ((Data, VideoCodec) -> Void)?
    var onProjectionVideoReady: (() -> Void)?
    var onFailure: (() -> Void)?
    var onMediaStalled: ((String) -> Void)?

    /// 1.10.8: route car mic open/close to both outputs.
    func setCarMicOpen(_ open: Bool, isCall: Bool = false, preserveCallState: Bool = false) {
        wiredCarLife.setCarMicOpen(open, isCall: isCall, preserveCallState: preserveCallState)
        carLife.setCarMicOpen(open, isCall: isCall, preserveCallState: preserveCallState)
    }
    func callTest(_ action: CallProbeAction, update: @escaping (CallProbeStatus) -> Void) {
        wiredCarLife.callTest(action, update: update)
    }
    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, advertise: Bool = true) {
        NativeMicrophone.carMicOpen = { [weak self] open, isCall, preserve in
            self?.setCarMicOpen(open, isCall: isCall, preserveCallState: preserve)
        }
        NativeMicrophone.carMicFallback = { [weak self] meter in
            self?.wiredCarLife.setCarMicFallback(meter: meter)
        }
        MicAutoTester.carMicOpen = NativeMicrophone.carMicOpen
        let listening = onListening
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            // 触摸坐标归一化基准（touches() 的 guard 依赖它）；
            // 1.8.0 清理误删此赋值，displaySize 恒 nil，触屏全丢。
            self.displaySize = (configuration.width, configuration.height)
            if configuration.carLifeWiredEnabled {
                self.wiredCarLife.onLog = { [weak self] in self?.log($0) }
                self.wiredCarLife.onState = { [weak self] in self?.onCarLifeState?($0) }
                self.wiredCarLife.onConnected = { [weak self] in self?.onCarLifeConnected?() }
                self.wiredCarLife.onUSBState = { [weak self] in self?.onCarLifeUSBState?($0, $1) }
                self.wiredCarLife.onHandshakeEvent = { [weak self] in self?.onCarLifeHandshakeEvent?($0) }
                self.wiredCarLife.onTouches = { [weak self] in self?.touches(source: "carlife", $0) }
                self.wiredCarLife.onControl = { [weak self] in self?.press($0) }
                self.wiredCarLife.onKeyframeRequest = { [weak self] in self?.requestKeyFrame(reason: $0) }
                self.wiredCarLife.onCarMicPCM = { [weak self] data, channel, id in self?.feedCarMicPCM(data, channel: channel, id: id) }
                if self.deferWiredStart {
                    self.pendingWiredStart = (configuration.width, configuration.height, configuration.maxFPS)
                    self.log(CWL("有线 CarLife：等待 iAP2 配对完成再打开车机会话"))
                } else {
                    self.wiredCarLife.start(width: configuration.width, height: configuration.height, fps: configuration.maxFPS)
                }
            }
            if configuration.carLifeEnabled {
                self.carLife.onLog = { [weak self] in self?.log($0) }
                self.carLife.onState = { [weak self] in self?.onCarLifeState?($0) }
                self.carLife.onConnected = { [weak self] in self?.onCarLifeConnected?() }
                self.carLife.onHandshakeEvent = { [weak self] in self?.onCarLifeHandshakeEvent?($0) }
                self.carLife.onTouches = { [weak self] in self?.touches(source: "carlife", $0) }
                self.carLife.onControl = { [weak self] in self?.press($0) }
                self.carLife.onKeyframeRequest = { [weak self] in self?.requestKeyFrame(reason: $0) }
                self.carLife.onCarMicPCM = { [weak self] data, channel, id in self?.feedCarMicPCM(data, channel: channel, id: id) }
                self.carLife.start(targetAddress: configuration.carLifeAddress, width: configuration.width,
                                   height: configuration.height, fps: configuration.maxFPS)
            }
            do { self.airPlayIdentity = advertise ? try AirPlayCredentials() : nil }
            catch { self.fail(CWL("AirPlay 身份创建失败：{1}", [String(describing: error.localizedDescription)])); return }
            if configuration.audioEnabled {
                do {
                    for bits: UInt64 in [0x10000000, 0x20000000, 0x40000000] {
                        let format = try ReceiverAudioFormat(bits: bits)
                        _ = try NativeAudioDecoder(format: format)
                        _ = try NativeOpusEncoder(rate: format.sampleRate)
                    }
                    self.log(CWL("原生 Opus 语音编解码器可用（16/24/48 kHz）"))
                } catch { self.fail(CWL("无线音频编解码器不可用：{1}", [String(describing: error.localizedDescription)])); return }
            }
            self.log(CWL("请求 {1}×{2} @ {3} FPS，{4}；音频{5}", [String(describing: configuration.width), String(describing: configuration.height), String(describing: configuration.maxFPS), String(describing: configuration.videoCodec.displayName), String(describing: configuration.audioEnabled ? CWL("已启用（PCM/AAC/Opus）") : CWL("已关闭"))]))
            self.listen(configuration: configuration, identity: identity, port: configuration.port, onReady: listening)
        }
    }
    private func listen(configuration: ReceiverConfiguration, identity: AccessoryIdentity, port: UInt16?, onReady: ((UInt16) -> Void)?) {
        let generation = self.generation
        do {
            let candidate = try NWListener(using: .tcp, on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
            if let airPlayIdentity {
                let features = CarPlayInfo.features(audio: configuration.audioEnabled)
                let txt: [String: String] = ["deviceid": configuration.deviceID,
                    "features": String(format: "0x%x,0x%x", UInt32(truncatingIfNeeded: features), UInt32(truncatingIfNeeded: features >> 32)),
                    "flags": "0x4", "model": "TDSCarKit1,1", "srcvers": "509.11", "protovers": "1.1",
                    "pi": airPlayIdentity.identifier, "pk": airPlayIdentity.signingKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()]
                candidate.service = NWListener.Service(name: configuration.name, type: "_airplay._tcp", txtRecord: NWTXTRecord(txt))
                candidate.serviceRegistrationUpdateHandler = { [weak self] change in self?.log(CWL("Bonjour 注册状态：{1}", [String(describing: change)])) }
            }
            listener = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.generation == generation, self.listener === candidate else { return }
                switch state {
                case .ready:
                    guard let actualPort = candidate.port?.rawValue else { self.fail(CWL("监听器未获得端口")); return }
                    self.log(CWL("原生 RTSP 监听器已在端口 {1} 就绪", [String(describing: actualPort)]))
                    let advertiseDiscovery = self.airPlayIdentity != nil
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if advertiseDiscovery {
                            let service = NetService(domain: "local.", type: ReceiverConfiguration.discoveryType,
                                name: configuration.name, port: Int32(actualPort))
                            service.setTXTRecord(NetService.data(fromTXTRecord: [
                                "app": Data("TDSCarKit".utf8), "deviceid": Data(configuration.deviceID.utf8)]))
                            self.discoveryService?.stop(); self.discoveryService = service; service.publish()
                            self.onLog?(CWL("正在通过 {1} 发布 {2}", [String(describing: ReceiverConfiguration.discoveryType), String(describing: configuration.name)]))
                        }
                        onReady?(actualPort)
                    }
                case .failed(let error):
                    if port != nil, case .posix(.EADDRINUSE) = error {
                        self.log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                        candidate.cancel(); self.listener = nil
                        self.listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
                    } else { self.fail(CWL("监听器失败：{1}", [String(describing: error.localizedDescription)])) }
                default: break
                }
            }
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                guard let self, self.generation == generation, self.listener === candidate,
                      self.connections.count < 8 else { connection.cancel(); return }
                let id = UUID(); self.connections[id] = connection
                let state = SessionState(credentials: self.airPlayIdentity)
                self.sessions[id] = state
                if case .hostPort(let host, _) = connection.endpoint { state.peerAddress = "\(host)" }
                connection.stateUpdateHandler = { [weak self, weak connection] update in
                    guard let self, let connection else { return }
                    switch update {
                    case .ready:
                        self.log(CWL("收到控制连接"))
                        self.receive(connection, id: id, state: state, configuration: configuration, identity: identity)
                    case .failed, .cancelled:
                        if self.sessions[id] === state, let media = state.media, media === self.currentMedia {
                            self.channelClosed("控制 \(update)")
                        }
                        state.media?.stop(); self.sessions.removeValue(forKey: id); self.connections.removeValue(forKey: id)
                    default: break
                    }
                }
                connection.start(queue: self.queue)
            }
            candidate.start(queue: queue)
        } catch let error as NWError {
            if port != nil, case .posix(.EADDRINUSE) = error {
                log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
            } else { fail(CWL("无法创建监听器：{1}", [String(describing: error.localizedDescription)])) }
        } catch { fail(CWL("无法创建监听器：{1}", [String(describing: error)])) }
    }

    private func fail(_ message: String) {
        log(message); stopOnQueue()
        DispatchQueue.main.async { [weak self] in self?.onFailure?() }
    }

    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }
    /// Opens the deferred wired EA session exactly once per start.
    func openWiredSession(reason: String) {
        queue.async { [weak self] in
            guard let self, let pending = self.pendingWiredStart else { return }
            self.pendingWiredStart = nil
            self.log(reason)
            self.wiredCarLife.start(width: pending.width, height: pending.height, fps: pending.fps)
        }
    }
    private var activeMedia: CarPlayMediaSession? { sessions.values.first(where: { $0.media != nil })?.media }
    /// All fingers currently held by `source` (normalized 0…1); an empty list releases them.
    func touches(source: String, _ points: [TouchPoint]) {
        queue.async { [weak self] in
            guard let self, let size = self.displaySize else { return }
            let report = self.touchSlots.update(source: source, points: points)
            guard !report.isEmpty else { return }
            // 1.10.18 触摸校正：偏移 ±5%、缩放 95%–105%，归一化钳位防越界。
            let d = UserDefaults.standard
            let scale = min(1.05, max(0.95, d.object(forKey: "duylTouchScale") as? Double ?? 1))
            let offX = min(0.05, max(-0.05, d.object(forKey: "duylTouchOffsetX") as? Double ?? 0))
            let offY = min(0.05, max(-0.05, d.object(forKey: "duylTouchOffsetY") as? Double ?? 0))
            func calibrated(_ v: Double, _ off: Double) -> Double {
                min(max((v - 0.5) * scale + 0.5 + off, 0), 1)
            }
            let contacts = report.map { entry in
                CarPlayInfo.TouchContact(slot: entry.slot,
                    x: UInt16(clamping: Int((calibrated(entry.x, offX) * Double(max(size.width - 1, 0))).rounded())),
                    y: UInt16(clamping: Int((calibrated(entry.y, offY) * Double(max(size.height - 1, 0))).rounded())),
                    down: entry.down)
            }
            self.activeMedia?.touch(contacts)
        }
    }
    func press(_ control: CarPlayControl) {
        queue.async { [weak self] in self?.pressOnQueue(control) }
    }

    private func pressOnQueue(_ control: CarPlayControl) {
        log(CWL("注入 CarPlay 按键：{1}（媒体会话{2}）",
                [control.title, activeMedia == nil ? CWL("无") : CWL("有")]))
        guard let media = activeMedia else {
            log(CWL("CarPlay 尚未连接，无法发送「{1}」", [control.title]))
            return
        }
        let knobUp = CarPlayInfo.knobReport()
        switch control {
        case .home: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(home: true), release: knobUp)
        case .back: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(back: true), release: knobUp)
        case .select: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(select: true), release: knobUp)
        case .knobPrevious: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: -1), release: knobUp)
        case .knobNext: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: 1), release: knobUp)
        case .previous: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.previous.rawValue]), release: Data([0]))
        case .playPause: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.playPause.rawValue]), release: Data([0]))
        case .next: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.next.rawValue]), release: Data([0]))
        case .play: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.play.rawValue]), release: Data([0]))
        case .pause: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.pause.rawValue]), release: Data([0]))
        case .siri: media.requestSiri()
        case .hookSwitch: media.pressHID(CarPlayInfo.HID.telephony, Data([CarPlayInfo.TelephonyKey.hookSwitch.rawValue]), release: Data([0]))
        }
    }
    /// Day/night appearance for CarPlay. Remembered across sessions and sent once the event channel is up.
    func setNightMode(_ night: Bool) {
        queue.async { [weak self] in
            guard let self, self.nightMode != night else { return }
            self.nightMode = night
            self.sessions.values.forEach { $0.media?.setNightMode(night) }
        }
    }
    /// Thread-safe entry for decoders (local display, CarLife outputs).
    func requestKeyFrame(reason: String) {
        queue.async { [weak self] in self?.requestKeyFrameOnQueue(reason: reason) }
    }
    private func requestKeyFrameOnQueue(reason: String) {
        let now = DispatchTime.now()
        if keyframeWantedSince == nil { keyframeWantedSince = now; keyframeAttempts = 0; keyframeReason = reason }
        // 250 ms throttle: several viewers recovering together share one request.
        if let last = keyframeLastSent, now.uptimeNanoseconds - last.uptimeNanoseconds < 250_000_000 { return }
        sendKeyFrameRequest()
    }
    private func sendKeyFrameRequest() {
        guard keyframeWantedSince != nil else { return }
        guard let media = currentMedia, media.hasEventChannel else { return }
        keyframeAttempts += 1
        keyframeLastSent = .now()
        guard media.requestKeyFrame() else { return }
        if keyframeAttempts == 1 { log(CWL("已请求关键帧（{1}）", [String(describing: keyframeReason)])) }
        guard keyframeAttempts < 8 else {
            log(CWL("iPhone 未响应关键帧请求（已重试 {1} 次），等待自然关键帧", [String(describing: keyframeAttempts)]))
            keyframeWantedSince = nil
            // 只处理曾正常出图且有反馈的有线投屏。静态画面、单次缺帧不是断线。
            if media.wiredCarLifeEnabled, let frame = lastProjectionFrameAt, let feedback = lastFeedbackAt,
               ProcessInfo.processInfo.systemUptime - max(frame, feedback) >= 10 {
                channelClosed("关键帧请求耗尽，画面与反馈均停滞", unresponsive: true)
            }
            return
        }
        let run = generation, pending = keyframeWantedSince
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.generation == run, self.keyframeWantedSince == pending else { return }
            self.sendKeyFrameRequest()
        }
    }
    private func keyframeArrived() {
        guard let since = keyframeWantedSince else { return }
        keyframeWantedSince = nil
        let ms = (DispatchTime.now().uptimeNanoseconds - since.uptimeNanoseconds) / 1_000_000
        log(CWL("关键帧已到达（{1} ms，{2} 次请求）", [String(describing: ms), String(describing: keyframeAttempts)]))
    }
    private static func containsRandomAccess(_ accessUnit: Data, codec: VideoCodec) -> Bool {
        (try? AnnexB.units(in: accessUnit))?.contains { codec.isRandomAccess($0) } ?? false
    }
    // 通道关闭或关键帧重试耗尽后复核，不用 USB 心跳代替本机投屏健康状态。
    private func channelClosed(_ reason: String, unresponsive: Bool = false) {
        guard lastProjectionFrameAt != nil, let stalled = onMediaStalled else { return }
        let check = UUID()
        channelCheckID = check
        let closedAt = ProcessInfo.processInfo.systemUptime
        log("[MEDIA-HEALTH] \(reason)，2秒后复核投屏")
        func recheck() {
            guard self.channelCheckID == check, let lastFrame = self.lastProjectionFrameAt else { return }
            let media = self.currentMedia
            let video = media?.hasVideoChannel == true
            let event = media?.hasEventChannel == true
            let now = ProcessInfo.processInfo.systemUptime
            let feedback = self.lastFeedbackAt ?? 0
            let decision = ProjectionRecovery.check(elapsed: now - closedAt, channelsReady: event && video,
                unresponsive: unresponsive, newFrame: lastFrame > closedAt && now - lastFrame < 6,
                newFeedback: feedback > closedAt && now - feedback < 6, call: media?.callInProgress == true,
                callPCM: media?.hasRecentCallPCM == true)
            if decision == .healthy {
                self.log("[MEDIA-HEALTH] 通道已恢复，取消重连")
                return
            }
            if decision == .wait {
                if now - closedAt < 4 { self.log("[MEDIA-HEALTH] 仍有活动，暂缓重连：视频=\(video) 电话=\(media?.callInProgress == true)") }
                self.queue.asyncAfter(deadline: .now() + 2) { recheck() }
                return
            }
            self.log("[MEDIA-HEALTH] 投屏失效：事件=\(event) 视频=\(video) 距上帧=\(Int((now - lastFrame) * 1000))ms 距反馈=\(feedback > 0 ? Int((now - feedback) * 1000) : -1)ms")
            self.channelCheckID = UUID()
            // 只退役本轮本机控制和媒体，保留监听、USB、车机握手与画中画。
            if let media, let id = self.sessions.first(where: { $0.value.media === media })?.key {
                self.sessions.removeValue(forKey: id)?.media = nil
                self.connections.removeValue(forKey: id)?.cancel()
                media.stop()
            }
            self.currentMedia = nil
            self.touchSlots.reset()
            self.localSkipping = false
            self.keyframeWantedSince = nil
            self.projectionCallback?.cancel()
            let work = DispatchWorkItem { stalled(reason) }
            self.projectionCallback = work
            DispatchQueue.main.async(execute: work)
        }
        queue.asyncAfter(deadline: .now() + 2) { recheck() }
    }

    private func stopOnQueue() {
        projectionCallback?.cancel(); projectionCallback = nil
        channelCheckID = UUID(); lastProjectionFrameAt = nil; lastFeedbackAt = nil; currentMedia = nil
        DispatchQueue.main.async { [weak self] in self?.discoveryService?.stop(); self?.discoveryService = nil }
        generation = UUID(); listener?.cancel(); listener = nil
        carLife.stop()
        pendingWiredStart = nil
        wiredCarLife.stop()
        localSkipping = false; keyframeWantedSince = nil; keyframeLastSent = nil; keyframeAttempts = 0
        touchSlots.reset()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        sessions.values.forEach { $0.media?.stop() }; sessions.removeAll()
    }
    private final class SessionState {
        var parser = RTSPParser()
        var authenticated = false
        var setup: PairSetup?
        var verify: PairVerify?
        var cipher: ControlCipher?
        var media: CarPlayMediaSession?
        var peerAddress = ""
        init(credentials: AirPlayCredentials?) {
            if let credentials {
                setup = PairSetup(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try credentials.saveController($0, key: $1)
                }
                verify = PairVerify(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try? credentials.controller($0)
                }
            }
        }
    }
    private func receive(_ connection: NWConnection, id: UUID, state: SessionState,
                         configuration: ReceiverConfiguration, identity: AccessoryIdentity) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            do {
                if let data, !data.isEmpty {
                    var input = data
                    while true {
                        let plaintext = try state.cipher?.receive(input) ?? input
                        guard let request = try state.parser.append(plaintext, maximumRequests: 1).first else { break }
                        self.log(CWL("{1} {2} [{3} 字节]", [String(describing: request.method), String(describing: request.target.prefix(100)), String(describing: request.body.count)]))
                        let response = try self.respond(request, state: state, configuration: configuration, identity: identity)
                        let encoded = response.encoded(for: request)
                        let wire = try state.cipher?.encrypt(encoded) ?? encoded
                        connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                            if let error { self?.log(CWL("控制通道写入失败：{1}", [String(describing: error.localizedDescription)])); connection.cancel() }
                        })
                        input = Data()
                        if state.cipher == nil, let keys = state.verify?.keys {
                            // M4 is plaintext. Only subsequent bytes use the negotiated record keys.
                            state.cipher = ControlCipher(readKey: keys.read, writeKey: keys.write)
                            input = state.parser.takeBufferedData()
                            self.log(CWL("Pair-Verify 已通过，已启用加密控制"))
                            let run = self.generation
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.generation == run else { return }
                                self.onControlVerified?()
                            }
                        }
                    }
                }
                if complete || error != nil {
                    self.finishReceive(connection, id: id, state: state)
                }
                else { self.receive(connection, id: id, state: state, configuration: configuration, identity: identity) }
            } catch {
                self.log(CWL("控制连接被拒绝：{1}", [String(describing: error)]))
                self.finishReceive(connection, id: id, state: state)
            }
        }
    }
    /// 1.9.9: ch5 head-unit mic frames arrive on CarLife queues;
    /// hop to the receiver queue and into the live media session.
    private func feedCarMicPCM(_ data: Data, channel: Int, id: Int) {
        MicAutoTester.active?.feedCarPCM(data)
        queue.async { [weak self] in self?.currentMedia?.feedCarMicPCM(data, channel: channel, id: id) }
    }
    private func finishReceive(_ connection: NWConnection, id: UUID, state: SessionState) {
        connection.cancel(); connections.removeValue(forKey: id)
    }
    private func respond(_ request: RTSPRequest, state: SessionState, configuration: ReceiverConfiguration,
                         identity: AccessoryIdentity) throws -> RTSPResponse {
        switch (request.method, request.target.components(separatedBy: "?")[0]) {
        case ("OPTIONS", _): return RTSPResponse()
        case ("SETUP", _):
            guard state.cipher != nil, state.authenticated, let secret = state.verify?.mediaSecret else {
                throw ProtocolError.malformed(CWL("在配件会话通过验证前收到 SETUP"))
            }
            if state.media == nil {
                let media = CarPlayMediaSession(queue: queue, secret: secret, peerAddress: state.peerAddress,
                                                audioEnabled: configuration.audioEnabled, hevc: configuration.videoCodec == .h265)
                media.onLog = { [weak self] in self?.log($0) }
                media.wiredCarLifeEnabled = configuration.carLifeWiredEnabled
                media.onChannelClosed = { [weak self, weak media] reason in
                    guard let self, let media, self.currentMedia === media else { return }
                    self.channelClosed(reason)
                }
                media.onMicrophoneState = { [weak self] capturing, detail in self?.onMicrophoneState?(capturing, detail) }
                // 1.8.9: wired CarLife audio PCM forward.
                // Only claim the PCM tap when a CarLife output exists;
                // otherwise CarPlayAudio keeps local playback (iPad mode).
                if configuration.carLifeEnabled || configuration.carLifeWiredEnabled {
                    media.onAudio = { [weak self] event in
                        guard let self else { return }
                        if configuration.carLifeEnabled { self.carLife.appendAudio(event) }
                        if configuration.carLifeWiredEnabled { self.wiredCarLife.appendAudio(event) }
                    }
                }
                if let nightMode { media.setNightMode(nightMode) }
                var reportedProjectionVideo = false
                let projectionVideoReady = onProjectionVideoReady
                media.onVideo = { [weak self, weak media] data, codec in
                    guard let self, let media, self.currentMedia === media else { return }
                    self.lastProjectionFrameAt = ProcessInfo.processInfo.systemUptime
                    let keyframe = Self.containsRandomAccess(data, codec: codec)
                    if keyframe, !reportedProjectionVideo, let projectionVideoReady {
                        reportedProjectionVideo = true
                        let work = DispatchWorkItem { projectionVideoReady() }
                        self.projectionCallback = work
                        DispatchQueue.main.async(execute: work)
                    }
                    if keyframe { self.keyframeArrived() }
                    if configuration.carLifeEnabled { self.carLife.append(data, codec: codec) }
                    if configuration.carLifeWiredEnabled { self.wiredCarLife.append(data, codec: codec) }
                    guard self.localVideoEnabled else { return }
                    if self.localSkipping {
                        guard keyframe, self.localInFlight < self.maximumLocalInFlight / 2 else { return }
                        self.localSkipping = false
                    } else if self.localInFlight >= self.maximumLocalInFlight, !keyframe {
                        self.localSkipping = true
                        self.requestKeyFrameOnQueue(reason: CWL("本机显示积压"))
                        return
                    }
                    self.localInFlight += 1
                    DispatchQueue.main.async { [weak self] in
                        self?.onVideo?(data, codec)
                        self?.queue.async { [weak self] in
                            if let self { self.localInFlight = max(0, self.localInFlight - 1) }
                        }
                    }
                }
                state.media = media
                // 新会话取消上代排队中的恢复或首帧通知。保留本轮曾出图的时间，
                // 以便新流在首帧前断开时也能恢复；旧时间早于关闭时间，不算新帧。
                projectionCallback?.cancel(); projectionCallback = nil
                channelCheckID = UUID(); lastFeedbackAt = nil
                keyframeWantedSince = nil; keyframeLastSent = nil
                currentMedia = media
            }
            do {
                return RTSPResponse(body: try state.media!.setup(request.body), contentType: "application/x-apple-binary-plist")
            } catch let refusal as CarPlayMediaSession.VerifiedMediaStreams.Refusal {
                log(refusal == .reusedID ? "CarPlay screen: retired stream ID; a fresh video SETUP is required"
                                         : "CarPlay screen: stream ID history full; a new verified control session is required")
                return RTSPResponse(status: 455, reason: "Method Not Valid in This State")
            }
        case ("RECORD", _):
            guard state.media != nil else { throw ProtocolError.malformed(CWL("在 SETUP 前收到 RECORD")) }
            log(CWL("已接受 CarPlay RECORD，正在等待视频"))
            return RTSPResponse()
        case ("POST", "/pair-setup"):
            guard state.cipher == nil, let setup = state.setup else { throw ProtocolError.malformed(CWL("pair-setup 不可用")) }
            let fields = try TLV8.decode(request.body)
            log(CWL("Pair-Setup 状态 {1}，方法 {2}", [String(describing: fields[6]?.first ?? 0), String(describing: fields[0]?.first.map(String.init) ?? CWL("缺失"))]))
            let pairingState = fields[6]?.first ?? 0
            if pairingState == 3 {
                let publicKeyLength = fields[3].map { String($0.count) } ?? "缺失"
                let proofLength = fields[4].map { String($0.count) } ?? "缺失"
                log("Pair-Setup SRP 字段长度：公钥 \(publicKeyLength) 字节，证明 \(proofLength) 字节")
            }
            let started = ProcessInfo.processInfo.systemUptime
            defer {
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                log("Pair-Setup 状态 \(pairingState) 处理耗时：\(elapsed) ms")
            }
            let body = try setup.handle(request.body)
            if setup.complete { log(CWL("Pair-Setup 已完成，已保存通过验证的控制端")) }
            return RTSPResponse(body: body, contentType: "application/pairing+tlv8")
        case ("POST", "/pair-verify"):
            guard state.cipher == nil, let verify = state.verify else { throw ProtocolError.malformed(CWL("pair-verify 不可用")) }
            return RTSPResponse(body: try verify.handle(request.body), contentType: "application/pairing+tlv8")
        case ("GET", "/info"), ("POST", "/info"):
            let info = CarPlayInfo.build(configuration)
            return RTSPResponse(body: try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0),
                                contentType: "application/x-apple-binary-plist")
        case ("POST", "/auth-setup"):
            let body = try MFiSAP.respond(to: request.body, identity: identity)
            state.authenticated = true
            log(CWL("已生成 MFiSAP 响应，正在等待 iPhone 接受"))
            return RTSPResponse(body: body)
        case ("POST", "/feedback"):
            if let media = state.media, currentMedia === media { lastFeedbackAt = ProcessInfo.processInfo.systemUptime }
            if let feedback = try state.media?.feedback() {
                return RTSPResponse(body: feedback, contentType: "application/x-apple-binary-plist")
            }
            return RTSPResponse()
        case ("POST", "/command"):
            guard state.cipher != nil else { throw ProtocolError.malformed(CWL("验证完成前收到 command")) }
            if let command = try PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let type = command["type"] as? String ?? CWL("未知")
                log(CWL("CarPlay 命令：{1}；字段：{2}", [String(describing: type), String(describing: command.keys.sorted().joined(separator: ", "))]))
                if type == "requestUI" {
                    let url = (command["params"] as? [String: Any])?["url"] as? String
                    // "videoplayback:" is the parked-video player, which CarWithin does not offer.
                    if url == nil || url?.hasPrefix("videoplayback") == false {
                        DispatchQueue.main.async { [weak self] in self?.onCarUIRequested?() }
                    }
                }
                if type == "modesChanged", let params = command["params"] as? [String: Any] {
                    let modes = (params["modes"] as? [String: Any]) ?? params
                    var phoneActivity: Bool?
                    for state in modes["appStates"] as? [[String: Any]] ?? [] {
                        guard let app = (state["appStateID"] as? NSNumber)?.intValue,
                              app == 2,
                              let entity = (state["entity"] as? NSNumber)?.intValue,
                              (0...2).contains(entity) else { continue }
                        phoneActivity = entity == 1
                    }
                    if let phoneActivity {
                        log("[CALL-STATE] modesChanged appStateID=2 电话占用=\(phoneActivity)")
                        wiredCarLife.setPhoneActivity(phoneActivity)
                    }
                    for resource in params["resources"] as? [[String: Any]] ?? [] {
                        // 1.10.20 modesChanged通话实体判别日志
                        let fields = ["resourceID", "entity", "permanentEntity", "transferType", "transferPriority", "takeConstraint", "borrowConstraint", "unborrowConstraint"].compactMap { key -> String? in
                            guard let value = resource[key] as? NSNumber else { return nil }
                            return "\(key)=\(value)"
                        }
                        log(CWL("[CALL-STATE] modesChanged 资源：{1}", [String(describing: fields.joined(separator: ", "))]))
                    }
                }

            }
            return RTSPResponse()
        case ("TEARDOWN", _):
            // Log only protocol structure, never arbitrary values or credentials.
            if let values = try? PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let types = (values["streams"] as? [[String: Any]])?.compactMap { ($0["type"] as? NSNumber)?.intValue }
                log("CarPlay TEARDOWN details: keys=\(values.keys.sorted().joined(separator: ",")); streams=\(types.map { String(describing: $0) } ?? "absent (entire media session)")")
            } else {
                log("CarPlay TEARDOWN details: no property-list dictionary; bytes=\(request.body.count)")
            }
            if try state.media?.teardown(request.body) == true {
                if let media = state.media, media === currentMedia {
                    projectionCallback?.cancel(); projectionCallback = nil
                    channelCheckID = UUID(); lastFeedbackAt = nil; currentMedia = nil
                }
                state.media = nil
                log("CarPlay TEARDOWN: all media stopped; control connection may remain open")
            }
            return RTSPResponse()
        default:
            log(CWL("尚未实现：{1} {2}；未占用会话", [String(describing: request.method), String(describing: request.target.prefix(80))]))
            return RTSPResponse(status: 501, reason: "Not Implemented")
        }
    }
    private func log(_ message: String) { DispatchQueue.main.async { [weak self] in self?.onLog?(message) } }
}
