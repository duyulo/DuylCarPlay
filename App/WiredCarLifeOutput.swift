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
//  2. EA single-stream framing (confirmed by 2026-12-14 car log): an 8-byte outer
//     header [BE32 channel][BE32 inner length] wraps the standard CarLife frame.
//     First packet 00000001 0000000c 000420b4 00018001 08021000 = channel 1,
//     inner 12 bytes: 8-byte header (payload 4, stamp 0x20b4, id 98305) +
//     protobuf {1:2, 2:0} protocol version 2.0. Outbound frames get the same wrap.
import Foundation
import ExternalAccessory
import CallKit

final class WiredCarLifeOutput: NSObject {
    static let protocolName = "com.baidu.CarLifeVehicleProtocol"

    private let queue = DispatchQueue(label: "DuylCarPlay.carlife.wired", qos: .userInitiated)
    private var running = false
    private var generation = UUID()
    private var session: CarLifeSession?
    private var callObserver: CXCallObserver?
    private var pendingPhoneActivity = false
    private var callKitObserved = false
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
    // 1.9.4 log governance: media frames (video/audio) flooded
    // the rolling log with E1 hex, evicting identification and
    // subscription lines before export. Aggregate big frames
    // into a 5-second summary; small handshake frames keep hex.
    private var bigFrameCount = 0
    private var bigFrameBytes = 0
    private var bigFrameSummaryAt = Date.distantPast
    private var authAnswered = false
    private var sawStreamFrame = false // 推流状态回填来源
    private var identity: AccessoryIdentity?
    // OpenXPlay 会话层 EA 调度：双流在主 RunLoop，每轮一写
    // （<=64KiB），自调度续写。
    private var oxMainScheduled = false
    // EASession 创建失败自动重试（2026-12-15 日志：创建失败后
    // 无重试，98305 永不到达，连接卡死）。
    private var eaOpenRetryCount = 0
    // 流调度看门狗：.common 是伪模式集合，只能 schedule 不能
    // run（run 恒 .default），否则 openCompleted/首包永不派发。
    // EA 打开 2 秒无 openCompleted = 调度故障，降级 schedule
    // .default 重开一次；仍无则停止自动重开并记录。
    private var streamOpenCompleted = false
    private var openCompletedDowngradeDone = false
    private var forceDefaultSchedule = false
    // EA 拆除无条件执行（2026-12-15 日志：按当前调度模式决定
    // 拆不拆，旧流残留导致新 EASession 恒 nil）；open() 等旧
    // 会话释放宽限期。
    private var lastEACloseAt: Date?
    private var eaReleaseWaitScheduled = false
    private var oxMainLoopOn: Bool { UserDefaults.standard.bool(forKey: "duylLayerOXMainLoop") }

    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onConnected: (() -> Void)?
    /// 1.8.5 USB 实时状态（主线程）：EASession 已开=true+配件名；
    /// 配件断开/流关闭/停止=false。主页 USB 行与连接成功清状态靠它。
    var onUSBState: ((Bool, String?) -> Void)?
    private func emitUSBState(_ connected: Bool, _ name: String? = nil) {
        DispatchQueue.main.async { [weak self] in self?.onUSBState?(connected, name) }
    }
    /// 1.8.3 自动会话层判定信号：98305/98313（主线程）。
    var onHandshakeEvent: ((Int) -> Void)?
    var onTouches: (([TouchPoint]) -> Void)?
    var onControl: ((CarPlayControl) -> Void)?
    var onKeyframeRequest: ((String) -> Void)?
    /// 车机麦克风上行（ch5 0x58001）。
    var onCarMicPCM: ((Data, Int, Int) -> Void)?
    /// 1.10.8: forward car mic open/close (65572/65571).
    func setCarMicOpen(_ open: Bool, isCall: Bool = false, preserveCallState: Bool = false) {
        queue.async { [weak self] in self?.session?.setCarMicOpen(open, isCall: isCall, preserveCallState: preserveCallState) }
    }

    func setCarMicFallback(meter: CallUplinkMeter?) {
        queue.async { [weak self] in self?.session?.setCarMicFallback(meter: meter) }
    }

    func callTest(_ action: CallProbeAction, update: @escaping (CallProbeStatus) -> Void) {
        queue.async { [weak self] in
            guard let session = self?.session else {
                switch action {
                case .start, .inspect:
                    self?.log("[通话检测] 点击开始：当前无有线会话")
                    DispatchQueue.main.async {
                        update(CallProbeStatus(prompt: "请连接 USB，等待车机显示 CarPlay 画面。",
                                               observation: "检测未启动 · \(Date())\n当前无有线会话"))
                    }
                default: break
                }
                return
            }
            session.callTest(action) { status in DispatchQueue.main.async { update(status) } }
        }
    }

    func setPhoneActivity(_ active: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingPhoneActivity = active
            self.session?.setPhoneActivity(active)
        }
    }

    func start(width: Int, height: Int, fps: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.running = true
            let observer = CXCallObserver()
            self.callObserver = observer
            observer.setDelegate(self, queue: self.queue)
            self.eaOpenRetryCount = 0
            self.streamOpenCompleted = false
            self.openCompletedDowngradeDone = false; self.forceDefaultSchedule = false
            self.sawStreamFrame = false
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
                self.emitUSBState(false)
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
            if codec == .h264, !accessUnit.isEmpty {
                if !self.sawStreamFrame { self.log("CarLife 有线：CarPlay首帧已到（EA会话\(self.session == nil ? "未建，状态待回填" : "已建")）") }
                self.sawStreamFrame = true
                self.session?.markStreamReady()
            }
            self.feeder.onLog = { [weak self] in self?.log($0) }
            self.feeder.append(accessUnit, codec: codec, to: self.session)
        }
    }

    func appendAudio(_ event: CarLifeAudioEvent) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.session?.audio(event)
        }
    }

    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }

    // MARK: Accessory lifecycle

    @objc private func accessoryConnected(_ note: Notification) {
        guard let acc = note.userInfo?[EAAccessoryKey] as? EAAccessory else { return }
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.log("CarLife 有线：配件接入 \(acc.name) 协议=\(acc.protocolStrings.joined(separator: ","))")
            if acc.protocolStrings.contains(Self.protocolName), self.eaSession == nil {
                self.open(acc)
                // 1.6.9: open() refuses when connectedAccessories has no
                // matching accessory yet (list can lag the notification);
                // re-check once after 1 s so a genuine plug-in still opens.
                if self.eaSession == nil {
                    self.queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                        guard let self, self.running, self.eaSession == nil,
                              let fresh = EAAccessoryManager.shared().connectedAccessories.first(where: {
                                  $0.protocolStrings.contains(Self.protocolName)
                              }) else { return }
                        self.log("CarLife 有线：配件接入后重查 connectedAccessories 已有匹配配件，打开 EA 会话")
                        self.open(fresh)
                    }
                }
            }
        }
    }

    @objc private func accessoryDisconnected(_ note: Notification) {
        guard let acc = note.userInfo?[EAAccessoryKey] as? EAAccessory else { return }
        queue.async { [weak self] in
            guard let self, self.accessory?.connectionID == acc.connectionID else { return }
            self.log("CarLife 有线：配件断开 \(acc.name)")
            self.emitUSBState(false)
            self.closeEA(reason: CWL("USB 已断开"))
            if self.running { self.state(CWL("CarLife 有线：等待 USB 连接车机（左前口）")) }
        }
    }

    private func open(_ requested: EAAccessory) {
        guard eaSession == nil else { return }
        // 1.6.9: never build a session without a matching accessory.
        // 2026-12-15 log: after unplug (0 accessories) an EA session was
        // still opened from a stale accessory object and waited forever.
        // Resolve a fresh matching accessory from connectedAccessories;
        // none -> wait-for-USB state, the connect notification reopens.
        let connected = EAAccessoryManager.shared().connectedAccessories
        guard let acc = connected.first(where: {
                  $0.connectionID == requested.connectionID
                      && $0.protocolStrings.contains(Self.protocolName)
              }) ?? connected.first(where: { $0.protocolStrings.contains(Self.protocolName) }) else {
            log("CarLife 有线：无匹配配件（connectedAccessories \(connected.count) 个，无 \(Self.protocolName)），不建 EA 会话，等待 USB 接入")
            emitUSBState(false)
            state(CWL("CarLife 有线：等待 USB 连接车机（左前口）"))
            return
        }
        // 1.6.6 release wait: iOS refuses a second EASession for the
        // same protocol while the previous one is still releasing.
        // If we closed <1.5 s ago, defer instead of burning a failure.
        if eaSession == nil, let closed = lastEACloseAt {
            let wait = 1.5 - Date().timeIntervalSince(closed)
            if wait > 0 {
                if !eaReleaseWaitScheduled {
                    eaReleaseWaitScheduled = true
                    log("CarLife 有线：等待旧 EA 会话释放，\(String(format: "%.1f", wait)) 秒后打开")
                    let cid = acc.connectionID
                    queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                        guard let self else { return }
                        self.eaReleaseWaitScheduled = false
                        guard self.running, self.eaSession == nil else { return }
                        if let fresh = EAAccessoryManager.shared().connectedAccessories.first(where: {
                            $0.connectionID == cid && $0.protocolStrings.contains(Self.protocolName)
                        }) { self.open(fresh) }
                        else { self.state(CWL("CarLife 有线：等待 USB 连接车机（左前口）")) }
                    }
                }
                return
            }
        }
        guard let ea = EASession(accessory: acc, forProtocol: Self.protocolName) else {
            // 创建失败不卡死：每 2 秒用新取的配件对象重试，最多
            // 30 次（约 60 秒），运行中且配件仍连接时。
            eaOpenRetryCount += 1
            log("CarLife 有线：EASession 创建失败（第 \(eaOpenRetryCount) 次），2 秒后自动重试")
            state(CWL("CarLife 有线：USB 会话创建失败，自动重试中"))
            guard running, eaOpenRetryCount <= 30 else {
                if running { state(CWL("CarLife 有线：USB 会话创建失败，看运行日志")) }
                return
            }
            let cid = acc.connectionID
            queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.running, self.eaSession == nil else { return }
                if let fresh = EAAccessoryManager.shared().connectedAccessories.first(where: {
                    $0.connectionID == cid && $0.protocolStrings.contains(Self.protocolName)
                }) {
                    self.open(fresh)
                } else if let any = EAAccessoryManager.shared().connectedAccessories.first(where: {
                    $0.protocolStrings.contains(Self.protocolName)
                }) {
                    self.open(any)
                } else {
                    self.state(CWL("CarLife 有线：等待 USB 连接车机（左前口）"))
                }
            }
            return
        }
        eaOpenRetryCount = 0
        streamOpenCompleted = false
        accessory = acc; eaSession = ea
        inbound = Data(); outbound = []; outboundBytes = 0
        firstBytesLogged = false; authAnswered = false
        feeder.reset()
        let session = CarLifeSession(peer: acc.name, width: videoWidth, height: videoHeight, maxFPS: maxFPS, wired: true)
        session.log = { [weak self] in self?.log("CarLife 有线 \($0)") }
        session.onState = { [weak self] in self?.state($0) }
        session.onConnected = { [weak self] in DispatchQueue.main.async { self?.onConnected?() } }
        session.onHandshakeEvent = { [weak self] id in DispatchQueue.main.async { self?.onHandshakeEvent?(id) } }
        session.onTouches = { [weak self] in self?.onTouches?($0) }
        session.onControl = { [weak self] in self?.onControl?($0) }
        session.scheduleAfter = { [weak self] delay, work in self?.queue.asyncAfter(deadline: .now() + delay) { work() } }
        session.onKeyframeRequest = { [weak self] in self?.onKeyframeRequest?("CarLife 有线：\($0)") }
        session.onCarMicPCM = { [weak self] data, channel, id in self?.onCarMicPCM?(data, channel, id) }
        self.session = session
        session.setPhoneActivity(pendingPhoneActivity)
        if sawStreamFrame { session.markStreamReady(backfilled: true) }
        // One EA stream carries every channel; attach a link per channel sharing the stream.
        for channel in [1, 2, 3, 4, 5, 6] { session.attach(EALink(channel: channel, owner: self)) } // +ch4 TTS (1.8.9), +ch5 VR mic (1.9.9)
        if let callObserver { updatePhoneState(callObserver.calls) }
        emitUSBState(true, acc.name)
        state(CWL("CarLife 有线：USB 已连接，等待车机握手"))
        log("CarLife 有线：EASession 已打开，等待车机首包（若 15 秒无数据，检查车机是否已进百度 CarLife）")
        scheduleOpenCompletedWatchdog()
        if oxMainLoopOn {
            // Input scheduled before output, both on the main RunLoop
            // (unknown2). 1.6.9: schedule .common is driven by the main
            // loop's real modes; after a downgrade schedule .default.
            let scheduleMode: RunLoop.Mode = forceDefaultSchedule ? .default : .common
            if let input = ea.inputStream, let output = ea.outputStream {
                input.delegate = self; output.delegate = self
                input.schedule(in: .main, forMode: scheduleMode)
                output.schedule(in: .main, forMode: scheduleMode)
                input.open(); output.open()
                log("CarLife 有线：OpenXPlay会话层 EA双流 schedule=\(forceDefaultSchedule ? ".default（已降级）" : ".common") run=main RunLoop真实模式（input先于output），每轮一写")
            }
            return
        }
        // .common 是伪模式集合：schedule .common 把流注册进每个
        // 真实 common 模式，但 run .common 什么都不驱动，流事件
        // 永不派发。Crelay 会话层 schedule .common，run 恒 .default。
        let runLoopCommonOn = UserDefaults.standard.bool(forKey: "duylLayerRunLoopCommon")
        let scheduleCommon = runLoopCommonOn && !forceDefaultSchedule
        let scheduleMode: RunLoop.Mode = scheduleCommon ? .common : .default
        log("CarLife 有线：EA双流 schedule=\(scheduleCommon ? ".common" : ".default") run=.default（RunLoopCommon=\(runLoopCommonOn ? "开" : "关")\(forceDefaultSchedule ? "，已降级 schedule .default" : "")）")
        let run = generation
        let thread = Thread { [weak self] in
            guard let self, let input = ea.inputStream, let output = ea.outputStream else { return }
            input.delegate = self; output.delegate = self
            input.schedule(in: .current, forMode: scheduleMode)
            output.schedule(in: .current, forMode: scheduleMode)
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

    /// EA 打开后双流 2 秒无 openCompleted = 调度故障：降级
    /// schedule .default 重开一次；降级后仍无则停止自动重开，
    /// 记录并等待（不无限重试）。
    private func scheduleOpenCompletedWatchdog() {
        let gen = generation
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.running, self.generation == gen,
                  self.eaSession != nil, !self.streamOpenCompleted,
                  !self.firstBytesLogged else { return }
            if self.openCompletedDowngradeDone {
                self.log("CarLife 有线：降级 schedule .default 重开后仍无 openCompleted，停止自动重开（检查车机是否已进百度 CarLife）")
                self.state(CWL("CarLife 有线：等待车机握手（流未打开，看运行日志）"))
                return
            }
            self.openCompletedDowngradeDone = true
            self.forceDefaultSchedule = true
            self.watchdogReopen(
                reason: "EA 打开 2 秒无 openCompleted，判定调度故障，降级 schedule .default 重开")
        }
    }

    private func watchdogReopen(reason: String) {
        guard let acc = accessory else { return }
        log("CarLife 有线：\(reason)")
        closeEA(reason: CWL("看门狗自动重开"))
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.running, self.eaSession == nil else { return }
            if let fresh = EAAccessoryManager.shared().connectedAccessories.first(where: {
                $0.connectionID == acc.connectionID && $0.protocolStrings.contains(Self.protocolName)
            }) {
                self.open(fresh)
            } else {
                self.log("CarLife 有线：看门狗重开时无匹配配件，不建 EA 会话，等待 USB 接入")
                self.state(CWL("CarLife 有线：等待 USB 连接车机（左前口）"))
            }
        }
    }

    private var reopenAttempts = 0
    /// Crelay/OpenXPlay recover by reopening the EA session; do the same (max 5)
    /// instead of dying on the first protocol/stream failure.
    private func reopenAfterFailure(reason: String) {
        let acc = accessory
        closeEA(reason: reason)
        guard running, let acc, reopenAttempts < 5 else {
            if running { state(CWL("CarLife 有线：\(reason)，看运行日志")) }
            return
        }
        reopenAttempts += 1
        log("CarLife 有线：\(reason)，2 秒后重开 EA 会话（第 \(reopenAttempts) 次）")
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.running, self.eaSession == nil else { return }
            if EAAccessoryManager.shared().connectedAccessories.contains(where: { $0.connectionID == acc.connectionID }) {
                self.open(acc)
            } else {
                self.state(CWL("CarLife 有线：等待 USB 连接车机（左前口）"))
            }
        }
    }

    private func closeEA(reason: String) {
        // 无条件拆除（见 lastEACloseAt）：摘除双流、清 delegate、
        // 关 output 后关 input、释放会话。绝不按当前调度模式
        // 决定拆不拆——调度它们的模式可能已切换。
        if let ea = eaSession {
            for stream in [ea.outputStream, ea.inputStream] {
                stream?.remove(from: .main, forMode: .common)
                stream?.remove(from: .main, forMode: .default)
                stream?.delegate = nil
                stream?.close()
            }
            lastEACloseAt = Date()
            emitUSBState(false)
            log("CarLife 有线：EA 会话已释放（双流摘除+关闭，原因：\(reason)）")
        }
        oxMainScheduled = false
        streamOpenCompleted = false
        // Bump generation so the old stream thread exits even if a reopen
        // sets eaSession again before it next checks its loop condition.
        generation = UUID()
        session?.close(reason: reason, linkClosed: true); session = nil
        eaSession = nil; accessory = nil; streamThread = nil
        inbound = Data(); outbound = []; outboundBytes = 0
    }

    private func stopOnQueue() {
        generation = UUID(); running = false
        callObserver?.setDelegate(nil, queue: nil)
        callObserver = nil
        eaOpenRetryCount = 0
        streamOpenCompleted = false
        openCompletedDowngradeDone = false; forceDefaultSchedule = false
        timer?.cancel(); timer = nil
        NotificationCenter.default.removeObserver(self)
        EAAccessoryManager.shared().unregisterForLocalNotifications()
        closeEA(reason: CWL("CarPlay 已停止"))
    }

    // MARK: Stream I/O (delegate callbacks hop to queue)

    fileprivate var queuedBytes: Int { outboundBytes }
    fileprivate func enqueue(_ data: Data, audio: Bool = false) {
        // Called on queue via EALink.write. Cap the queue: if the head unit
        // stops draining, drop oldest whole frames instead of growing memory.
        // E1 (1.5.3): full outbound frame hex (EA outer header + inner frame)
        // for handshake-size frames, to compare byte-for-byte with inbound.
        if !audio, data.count <= 512 {
            log("CarLife 有线：E1 出站帧 \(data.count) 字节 hex=" + data.map { String(format: "%02x", $0) }.joined())
        } else {
            bigFrameCount += 1; bigFrameBytes += data.count
            if Date().timeIntervalSince(bigFrameSummaryAt) >= 5 {
                bigFrameSummaryAt = Date()
                log("CarLife 有线：媒体大帧汇总 近5秒 \(bigFrameCount) 帧 \(bigFrameBytes) 字节（视频/音频，不打 hex）")
                bigFrameCount = 0; bigFrameBytes = 0
            }
        }
        // Crelay 会话层分写：外头单独 write，body 分块 <=4096，
        // 不合并。入队时切分，每片在 flush 里单独 write()；部分
        // 写余量保持独立队列项，片边界不丢。
        let split = UserDefaults.standard.bool(forKey: "duylLayerSplitWrite")
        if split, data.count > 8 {
            outbound.append(Data(data.prefix(8))); outboundBytes += 8
            var rest = data.dropFirst(8)
            while !rest.isEmpty {
                let piece = Data(rest.prefix(4096))
                outbound.append(piece); outboundBytes += piece.count
                rest = rest.dropFirst(piece.count)
            }
            log("CarLife 有线：分写 外头8字节单独write + body分块≤4096（共\(data.count)字节）")
        } else {
            outbound.append(data); outboundBytes += data.count
        }
        while outboundBytes > 8 * 1024 * 1024, outbound.count > 1 {
            outboundBytes -= outbound.removeFirst().count
        }
        flush()
    }

    /// OpenXPlay 会话层：schedule exactly one write on the next main-loop turn;
    /// after writing, self-reschedule while the queue is non-empty.
    /// Queue mutation stays on `queue` (session confinement); the main
    /// loop only paces the writes, one head item (<=64KiB) per turn.
    private func scheduleOXMainWrite() {
        guard !oxMainScheduled else { return }
        oxMainScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.oxMainScheduled = false
                // 1.10.32 (GPT-6.3-astra): 有限连写治启动app卡顿——
                // 每轮最多4项或2ms先到让出，FIFO/短写偏移不变。
                let deadline = DispatchTime.now() + 0.002
                var writes = 0
                while writes < 4, DispatchTime.now() < deadline,
                      self.running, let output = self.eaSession?.outputStream,
                      output.hasSpaceAvailable, let head = self.outbound.first {
                    let chunk = Data(head.prefix(65536))
                    let written = chunk.withUnsafeBytes { output.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: chunk.count) }
                    if written <= 0 { break }
                    writes += 1
                    self.outboundBytes -= written
                    if written == head.count { self.outbound.removeFirst() }
                    else { self.outbound[0] = head.dropFirst(written); break }
                }
                if !self.outbound.isEmpty { self.scheduleOXMainWrite() }
            }
        }
    }

    private func flush(fromEvent: Bool = false) {
        _ = fromEvent
        if oxMainLoopOn { scheduleOXMainWrite(); return }
        guard let output = eaSession?.outputStream, output.hasSpaceAvailable else { return }
        // 百度单缓冲写：一个缓冲，hasSpaceAvailable 时整缓冲循环
        // 写，删已写字节（部分余量保持单缓冲头），不逐帧写。
        // Crelay 会话层分写时不合并分写片，逐片写（下方循环）。
        let splitOn = UserDefaults.standard.bool(forKey: "duylLayerSplitWrite")
        if !splitOn, !outbound.isEmpty {
            var buffer = outbound.reduce(into: Data()) { $0.append($1) }
            outbound = [buffer]
            while !buffer.isEmpty, output.hasSpaceAvailable {
                let written = buffer.withUnsafeBytes { output.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: buffer.count) }
                if written <= 0 || written < buffer.count {
                    log("CarLife 有线：百度单缓冲write 返回 \(written)/\(buffer.count) 字节 hasSpace=\(output.hasSpaceAvailable)")
                }
                if written <= 0 { break }
                outboundBytes -= written
                buffer = Data(buffer.dropFirst(written))
                outbound = buffer.isEmpty ? [] : [buffer]
            }
            return
        }
        while let head = outbound.first {
            let written = head.withUnsafeBytes { output.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: head.count) }
            // E1 (1.5.3): every write() return value / bytes actually written.
            if head.count <= 2048 {
                log("CarLife 有线：E1 write 返回 \(written)/\(head.count) 字节 队列余 \(outbound.count) 帧/\(outboundBytes) 字节 hasSpace=\(output.hasSpaceAvailable)")
            }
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
                firstBytesLogged = true; reopenAttempts = 0
                openCompletedDowngradeDone = false
                log("CarLife 有线：收到车机首包 \(count) 字节，前64字节=" +
                    inbound.prefix(64).map { String(format: "%02x", $0) }.joined())
            }
            drainInbound()
        }
    }

    private func drainInbound() {
        while inbound.count >= 8 {
            let bytes = [UInt8](inbound.prefix(8))
            func be32(_ at: Int) -> Int { Int(UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])) }
            let channel = be32(0), innerLength = be32(4)
            guard [1, 2, 3, 4, 5, 6].contains(channel), innerLength >= 8, innerLength <= 0x800000 else { // Crelay take dispatch+cap
                // Not an EA-wrapped frame. A bare 33-byte MFiSAP request is the only
                // other expected inbound shape; answer it once, raw, with the identity.
                if !authAnswered, session?.authenticated != true, inbound.count == 33, inbound.first == 1,
                   let identity, let response = try? MFiSAP.respond(to: inbound, identity: identity) {
                    authAnswered = true
                    log("CarLife 有线：检测到裸 MFiSAP 请求，已用内置身份应答 \(response.count) 字节")
                    inbound = Data()
                    enqueue(response)
                } else {
                    log("CarLife 有线：入站外层头无效 channel=\(channel) len=\(innerLength)，前64字节=" +
                        inbound.prefix(64).map { String(format: "%02x", $0) }.joined() + "，丢弃缓冲等待重同步")
                    inbound = Data()
                }
                return
            }
            guard inbound.count >= 8 + innerLength else { return }
            let rawFrame = Data(inbound[inbound.startIndex ..< inbound.startIndex + 8 + innerLength])
            var inner = Data(inbound[inbound.startIndex + 8 ..< inbound.startIndex + 8 + innerLength])
            inbound.removeFirst(8 + innerLength)
            do {
                guard let message = try CarLifeFraming.take(from: &inner, channel: channel) else {
                    log("CarLife 有线：ch\(channel) 内层帧不完整 innerLen=\(innerLength)")
                    continue
                }
                if !inner.isEmpty { log("CarLife 有线：ch\(channel) id=\(message.id) 内层余 \(inner.count) 字节") }
                if channel != 5 { log("CarLife 有线：收 ch\(message.channel) id=\(message.id) len=\(message.payload.count)") }
                // E1 (1.5.3): inbound 98305 full hex beside outbound frames.
                if message.id == 98305 {
                    log("CarLife 有线：E1 入站98305完整帧 \(rawFrame.count) 字节 hex=" + rawFrame.map { String(format: "%02x", $0) }.joined())
                }
                try session?.receive(message)
            } catch {
                log("CarLife 有线：协议错误 \(error.localizedDescription)，ch\(channel) innerLen=\(innerLength)")
                reopenAfterFailure(reason: CWL("协议错误"))
                return
            }
        }
    }

    private func log(_ message: String) { onLog?(message) }
    private func state(_ message: String) {
        onLog?(message)
        DispatchQueue.main.async { [weak self] in self?.onState?(message) }
    }
}

extension WiredCarLifeOutput: CXCallObserverDelegate {
    // 和有线收发共用串行队列。只读取状态，不保存来电标识或联系人。
    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        guard running, self.callObserver === callObserver else { return }
        callKitObserved = true
        let others = callObserver.calls.filter { $0.uuid != call.uuid }
        updatePhoneState(others + [call])
    }

    private func updatePhoneState(_ calls: [CXCall]) {
        let active = calls.filter { !$0.hasEnded }
        if active.contains(where: { !$0.hasConnected && !$0.isOutgoing }) {
            session?.setPhoneStateFromCallKit(.incoming)
        } else if active.contains(where: { !$0.hasConnected && $0.isOutgoing }) {
            session?.setPhoneStateFromCallKit(.dialing)
        } else {
            if !active.isEmpty || callKitObserved {
                session?.setPhoneStateFromCallKit(active.isEmpty ? .idle : .connected)
            }
        }
    }
}

extension WiredCarLifeOutput: StreamDelegate {
    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            switch eventCode {
            case .openCompleted:
                self.streamOpenCompleted = true
                self.log("CarLife 有线：流 openCompleted（\(aStream === self.eaSession?.inputStream ? "input" : aStream === self.eaSession?.outputStream ? "output" : "?")）")
                self.flush()
            case .hasBytesAvailable: self.readAvailable()
            case .hasSpaceAvailable: self.flush(fromEvent: true)
            case .errorOccurred:
                self.log("CarLife 有线：流错误 \(aStream.streamError?.localizedDescription ?? "?")")
                self.reopenAfterFailure(reason: CWL("USB 流错误"))
            case .endEncountered:
                self.log("CarLife 有线：流结束")
                self.reopenAfterFailure(reason: CWL("USB 已断开"))
            default: break
            }
        }
    }
}

/// Per-channel facade over the single EA stream; writes add the 8-byte EA wrap.
private final class EALink: CarLifeLink {
    let channel: Int
    private weak var owner: WiredCarLifeOutput?
    private var lastWrite = DispatchTime.now()
    init(channel: Int, owner: WiredCarLifeOutput) { self.channel = channel; self.owner = owner }
    var pendingBytes: Int { owner?.queuedBytes ?? 0 }
    var stalled: Bool { false }
    func write(_ data: Data) {
        lastWrite = .now()
        // EA 多路外头：[BE32 channel][BE32 inner length] + 内帧，
        // 与 Crelay WiredCarLifeFraming.encode 逐字节一致（1.5.5）。
        var wrapped = Data(capacity: data.count + 8)
        for value in [UInt32(channel), UInt32(data.count)] {
            withUnsafeBytes(of: value.bigEndian) { wrapped.append(contentsOf: $0) }
        }
        wrapped.append(data)
        owner?.enqueue(wrapped, audio: (3...5).contains(channel))
    }
    func close() {}
}


