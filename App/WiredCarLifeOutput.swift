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
import CoreBluetooth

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
    private var sawStreamFrame = false // 1.5.8 backfill source
    // 1.6.0 combo B: one piece per hasSpaceAvailable callback.
    private var eventSplitAwaitingSpace = false
    private var lastEventSplit = false // purge stale pieces on combo change
    private var identity: AccessoryIdentity?
    // 1.6.3 A/D: BT peripheral manager (bg mode declared in Info.plist),
    // pre-send deferred until output stream openCompleted.
    private var btPeripheralManager: CBPeripheralManager?
    private var pendingPreHandshakeMode: Int?
    // 1.6.4 C: OpenXPlay EA scheduling — streams on main RunLoop+Common,
    // one write per main-loop turn (<=64KiB), self-rescheduling.
    private var oxMainScheduled = false
    // 1.6.5: matrix resume must not stall. 2026-12-15 log: after a
    // session-factor restart EASession creation failed twice and nothing
    // retried, so no 98305 ever arrived to drive the resume. Retry the
    // open (re-fetching the accessory) and watchdog a silent EA session.
    private var eaOpenRetryCount = 0
    private var noFirstPacketCount = 0
    // 1.6.9: combo #16 stuck waiting for the first packet. Root cause:
    // streams were scheduled AND run in .common, a pseudo-mode set that
    // no real RunLoop mode drives, so openCompleted/hasBytesAvailable
    // never dispatched. Schedule may be .common; run is always .default.
    // Watchdogs: 2 s without any openCompleted = scheduling fault ->
    // downgrade to schedule .default and reopen once; watchdog reopens
    // (either watchdog) are capped at 2 per combo, then the combo is
    // skipped (resume index advances, in-app auto stop/start resumes).
    private var streamOpenCompleted = false
    private var openCompletedDowngradeDone = false
    private var forceDefaultSchedule = false
    // 1.6.6: 2026-12-15 log, stop/start then EASession creation failed
    // 10x in a row. Root cause: closeEA only tore streams down when
    // oxMainLoopOn was CURRENTLY on; combo #2 ran OX main-loop, matrix
    // then wrote the switch off for #3, so #2's streams stayed scheduled
    // on the main RunLoop, the old EASession never released the
    // protocol, and every new EASession() returned nil. Teardown is now
    // unconditional, and open() waits out a release grace period.
    private var lastEACloseAt: Date?
    private var eaReleaseWaitScheduled = false
    private var oxMainLoopOn: Bool { UserDefaults.standard.bool(forKey: "duylDiagOXMainLoop") }

    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onConnected: (() -> Void)?
    var onMatrixProgress: ((MatrixProgress) -> Void)?
    var onTouches: (([TouchPoint]) -> Void)?
    var onControl: ((CarPlayControl) -> Void)?
    var onKeyframeRequest: ((String) -> Void)?

    func start(width: Int, height: Int, fps: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.running = true
            self.eaOpenRetryCount = 0; self.noFirstPacketCount = 0
            self.streamOpenCompleted = false
            self.openCompletedDowngradeDone = false; self.forceDefaultSchedule = false
            UserDefaults.standard.removeObject(forKey: "duylDiagReopenEADoneManual")
            UserDefaults.standard.removeObject(forKey: "duylDiagRebuildDoneManual")
            // 1.6.8: bluetooth-peripheral experiment permanently disabled.
            // 2026-12-15 log: combo #10 auto-restart wrote the switch on,
            // CBPeripheralManager was created at wired start, and the
            // process crashed during iAP2 identification (after idps_tx,
            // before/at downgrade resend) on every start — same crash
            // signature as experiment D. Never create the manager again;
            // combo #10 runs as baseline. Info.plist bg declaration stays.
            UserDefaults.standard.set(false, forKey: "duylDiagBTPeripheral")
            self.btPeripheralManager = nil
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
            // 1.6.5: never stall here (matrix resume is driven by the HU
            // 98305, which cannot arrive without an EA session). Retry
            // every 2 s with a freshly fetched accessory object, up to
            // 30 attempts (~60 s), while running and still connected.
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
        inbound = Data(); outbound = []; outboundBytes = 0; eventSplitAwaitingSpace = false; lastEventSplit = false
        firstBytesLogged = false; authAnswered = false
        feeder.reset()
        let session = CarLifeSession(peer: acc.name, width: videoWidth, height: videoHeight, maxFPS: maxFPS)
        session.log = { [weak self] in self?.log("CarLife 有线 \($0)") }
        session.onState = { [weak self] in self?.state($0) }
        session.onMatrixProgress = { [weak self] p in DispatchQueue.main.async { self?.onMatrixProgress?(p) } }
        session.onConnected = { [weak self] in DispatchQueue.main.async { self?.onConnected?() } }
        session.onTouches = { [weak self] in self?.onTouches?($0) }
        session.onControl = { [weak self] in self?.onControl?($0) }
        session.scheduleAfter = { [weak self] delay, work in self?.queue.asyncAfter(deadline: .now() + delay) { work() } }
        session.onKeyframeRequest = { [weak self] in self?.onKeyframeRequest?("CarLife 有线：\($0)") }
        session.onReopenEARequest = { [weak self] in self?.reopenEAForHandshake() }
        session.onRebuildSessionRequest = { [weak self] in self?.rebuildWholeSession() }
        self.session = session
        if sawStreamFrame { session.markStreamReady(backfilled: true) }
        // One EA stream carries every channel; attach a link per channel sharing the stream.
        for channel in [1, 2, 3, 6] { session.attach(EALink(channel: channel, owner: self)) } // Crelay encode channels
        // 1.6.2 pre-handshake at EA open; 1.6.3 D defers it until the
        // output stream reports openCompleted.
        let preMode = UserDefaults.standard.integer(forKey: "duylDiagPreHandshake")
        if UserDefaults.standard.bool(forKey: "duylDiagPreAfterOpen"), preMode != 0 {
            pendingPreHandshakeMode = preMode
            log("CarLife 有线：预发模式 \(preMode) 改流 open 后发送（等 openCompleted）")
        } else {
            session.sendPreHandshake(mode: preMode)
        }
        state(CWL("CarLife 有线：USB 已连接，等待车机握手"))
        log("CarLife 有线：EASession 已打开，等待车机首包（若 15 秒无数据，检查车机是否已进百度 CarLife）")
        scheduleOpenCompletedWatchdog()
        scheduleFirstPacketWatchdog()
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
                log("CarLife 有线：实验C EA双流 schedule=\(forceDefaultSchedule ? ".default（已降级）" : ".common") run=main RunLoop真实模式（input先于output），每轮一写")
            }
            return
        }
        // 1.6.9 RunLoopCommon fix: .common (NSRunLoopCommonModes) is a
        // pseudo-mode set, not a runnable mode. Scheduling in .common
        // registers the streams in every common real mode, but running
        // the loop in .common drives nothing and stream events never
        // dispatch (combo #16: no openCompleted, no first packet).
        // Schedule .common when the switch is on, always run .default.
        let runLoopCommonOn = UserDefaults.standard.bool(forKey: "duylDiagRunLoopCommon")
        let scheduleCommon = runLoopCommonOn && !forceDefaultSchedule
        let scheduleMode: RunLoop.Mode = scheduleCommon ? .common : .default
        log("CarLife 有线：EA双流 schedule=\(scheduleCommon ? ".common" : ".default") run=.default（RunLoopCommon开关=\(runLoopCommonOn ? "开" : "关")\(forceDefaultSchedule ? "，已降级 schedule .default" : "")）")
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

    /// 1.6.9: EA open but neither stream reports openCompleted within
    /// 2 s = scheduling fault (combo #16 signature). Downgrade to
    /// schedule .default and reopen once; still nothing -> the shared
    /// watchdog budget (2 reopens per combo) runs out and the combo is
    /// skipped instead of stalling forever. Outside auto-matrix only
    /// the one downgrade reopen happens, then it stops and logs.
    private func scheduleOpenCompletedWatchdog() {
        let gen = generation
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.running, self.generation == gen,
                  self.eaSession != nil, !self.streamOpenCompleted,
                  !self.firstBytesLogged else { return }
            let matrix = UserDefaults.standard.bool(forKey: "duylDiagAutoMatrix")
            if !matrix, self.openCompletedDowngradeDone {
                self.log("CarLife 有线：降级 schedule .default 重开后仍无 openCompleted，停止自动重开（检查车机是否已进百度 CarLife）")
                self.state(CWL("CarLife 有线：等待车机握手（流未打开，看运行日志）"))
                return
            }
            let downgrading = !self.openCompletedDowngradeDone
            if downgrading {
                self.openCompletedDowngradeDone = true
                self.forceDefaultSchedule = true
            }
            self.watchdogReopenOrSkip(
                reason: downgrading
                    ? "EA 打开 2 秒无 openCompleted，判定调度故障，降级 schedule .default 重开"
                    : "EA 打开 2 秒仍无 openCompleted，自动重开 EA 会话",
                matrix: matrix)
        }
    }

    /// 1.6.5/1.6.9: EA session opens but the HU stays silent (no first
    /// packet in 10 s) during auto-matrix: reopen, at most 2 watchdog
    /// reopens per combo (shared with the openCompleted watchdog),
    /// then skip the combo. Never retry in place forever.
    private func scheduleFirstPacketWatchdog() {
        let gen = generation
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.running, self.generation == gen,
                  self.eaSession != nil, !self.firstBytesLogged,
                  UserDefaults.standard.bool(forKey: "duylDiagAutoMatrix") else { return }
            self.watchdogReopenOrSkip(reason: "EA 打开 10 秒无首包，自动重开 EA 会话",
                                      matrix: true)
        }
    }

    /// Shared watchdog budget: reopens 1 and 2 retry the same combo;
    /// the next watchdog firing skips it (matrix) so the run always
    /// advances. Outside matrix the caller already limited itself to
    /// the single downgrade reopen.
    private func watchdogReopenOrSkip(reason: String, matrix: Bool) {
        guard let acc = accessory else { return }
        if matrix, noFirstPacketCount >= 2 {
            skipCurrentMatrixCombo(reason: reason)
            return
        }
        if matrix { noFirstPacketCount += 1 }
        log("CarLife 有线：\(reason)（第 \(matrix ? noFirstPacketCount : 1) 次）\(matrix ? "，矩阵续跑索引保留" : "")")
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

    /// 1.6.9 matrix anti-stall: same combo, 2 watchdog reopens, still
    /// no first packet -> mark the combo skipped (untested), advance
    /// the resume index to N+1 and auto stop/start in-app via the
    /// existing holdRestart progress path. Last combo -> finished.
    private func skipCurrentMatrixCombo(reason: String) {
        let total = CarLifeSession.matrixCombos.count
        let current = min(max(UserDefaults.standard.integer(forKey: "duylDiagMatrixResumeIndex"), 0),
                          total - 1)
        let next = current + 1
        noFirstPacketCount = 0
        openCompletedDowngradeDone = false; forceDefaultSchedule = false
        closeEA(reason: CWL("组合无首包跳过"))
        if next >= total {
            UserDefaults.standard.removeObject(forKey: "duylDiagMatrixResumeIndex")
            log("CarLife 有线：组合 #\(current) 无首包跳过（未测，\(reason)），已是最后一组，自动矩阵结束")
            state(CWL("CarLife 有线：组合 #\(current) 无首包跳过（未测），矩阵结束"))
            DispatchQueue.main.async { [weak self] in
                self?.onMatrixProgress?(MatrixProgress(current: current, total: total,
                                                       finished: true, skipped: current))
            }
            return
        }
        UserDefaults.standard.set(next, forKey: "duylDiagMatrixResumeIndex")
        log("CarLife 有线：组合 #\(current) 无首包跳过（未测，\(reason)），续跑索引推进到 #\(next)，App 内自动停启续跑")
        state(CWL("CarLife 有线：组合 #\(current) 无首包跳过（未测），自动停启续跑 #\(next)"))
        DispatchQueue.main.async { [weak self] in
            self?.onMatrixProgress?(MatrixProgress(current: next, total: total,
                                                   holdRestart: true, skipped: current))
        }
    }

    /// 1.6.3 C: close and reopen the EA session on first 98305; the new
    /// session handshakes when the HU re-sends its version frame.
    private func reopenEAForHandshake() {
        guard let acc = accessory else { return }
        log("CarLife 有线：重开 EA 会话（首收98305后），新会话再握手")
        closeEA(reason: CWL("实验组重开 EA 会话"))
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.running, self.eaSession == nil else { return }
            if EAAccessoryManager.shared().connectedAccessories.contains(where: { $0.connectionID == acc.connectionID }) {
                self.open(acc)
            } else {
                self.state(CWL("CarLife 有线：等待 USB 连接车机（左前口）"))
            }
        }
    }

    /// 1.6.4 H: whole-session rebuild (close EA + fresh session +
    /// feeder reset via open) after repeated 98305 without progress;
    /// matrix resume index preserved by the session layer.
    private func rebuildWholeSession() {
        guard let acc = accessory else { return }
        log("CarLife 有线：整会话重建（98305重发未推进），新会话再握手")
        closeEA(reason: CWL("实验H整会话重建"))
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.running, self.eaSession == nil else { return }
            if EAAccessoryManager.shared().connectedAccessories.contains(where: { $0.connectionID == acc.connectionID }) {
                self.open(acc)
            } else {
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
        // 1.6.6: unconditional teardown (see lastEACloseAt). Reference
        // order (OpenXPlay/Crelay teardown): unschedule both streams,
        // nil delegates, close output then input, then release the
        // session. Never gate this on the current scheduling mode --
        // the mode that scheduled them may already have been switched
        // off by the matrix for the next combo.
        if let ea = eaSession {
            for stream in [ea.outputStream, ea.inputStream] {
                stream?.remove(from: .main, forMode: .common)
                stream?.remove(from: .main, forMode: .default)
                stream?.delegate = nil
                stream?.close()
            }
            lastEACloseAt = Date()
            log("CarLife 有线：EA 会话已释放（双流摘除+关闭，原因：\(reason)）")
        }
        oxMainScheduled = false
        streamOpenCompleted = false
        // Bump generation so the old stream thread exits even if a reopen
        // sets eaSession again before it next checks its loop condition.
        generation = UUID()
        session?.close(reason: reason); session = nil
        eaSession = nil; accessory = nil; streamThread = nil
        inbound = Data(); outbound = []; outboundBytes = 0; eventSplitAwaitingSpace = false; lastEventSplit = false
        pendingPreHandshakeMode = nil
    }

    private func stopOnQueue() {
        generation = UUID(); running = false
        eaOpenRetryCount = 0; noFirstPacketCount = 0
        streamOpenCompleted = false
        openCompletedDowngradeDone = false; forceDefaultSchedule = false
        btPeripheralManager = nil
        timer?.cancel(); timer = nil
        NotificationCenter.default.removeObserver(self)
        EAAccessoryManager.shared().unregisterForLocalNotifications()
        closeEA(reason: CWL("CarPlay 已停止"))
    }

    // MARK: Stream I/O (delegate callbacks hop to queue)

    fileprivate var queuedBytes: Int { outboundBytes }
    fileprivate func enqueue(_ data: Data) {
        // Called on queue via EALink.write. Cap the queue: if the head unit
        // stops draining, drop oldest whole frames instead of growing memory.
        // E1 (1.5.3): full outbound frame hex (EA outer header + inner frame)
        // for handshake-size frames, to compare byte-for-byte with inbound.
        if data.count <= 2048 {
            log("CarLife 有线：E1 出站帧 \(data.count) 字节 hex=" + data.map { String(format: "%02x", $0) }.joined())
        } else {
            log("CarLife 有线：E1 出站大帧 \(data.count) 字节 前64字节=" + data.prefix(64).map { String(format: "%02x", $0) }.joined())
        }
        // 1.5.8 split-write diagnostic (商鞅/嬴政: outer header own write,
        // body in <=4096 chunks, never merged). Split at enqueue so each
        // piece is its own write() in flush; partial-write remainder stays
        // a separate queue entry, preserving piece boundaries.
        let d = UserDefaults.standard
        let split = d.bool(forKey: "duylDiagAutoMatrix") ? d.bool(forKey: "duylDiagEffectiveSplitWrite")
                                                         : d.bool(forKey: "duylDiagSplitWrite")
        // 1.6.0 combo B: same outer/body split, but pieces are released
        // one per hasSpaceAvailable callback (see flush(fromEvent:)).
        let eventSplit = d.bool(forKey: "duylDiagAutoMatrix") && d.bool(forKey: "duylDiagEffectiveEventSplitWrite")
        if lastEventSplit, !eventSplit, !outbound.isEmpty {
            log("CarLife 有线：事件分写组合结束，丢弃未发残片 \(outbound.count) 片/\(outboundBytes) 字节，避免污染下一组合")
            outbound = []; outboundBytes = 0; eventSplitAwaitingSpace = false
        }
        lastEventSplit = eventSplit
        if split || eventSplit, data.count > 8 {
            outbound.append(Data(data.prefix(8))); outboundBytes += 8
            var rest = data.dropFirst(8)
            while !rest.isEmpty {
                let piece = Data(rest.prefix(4096))
                outbound.append(piece); outboundBytes += piece.count
                rest = rest.dropFirst(piece.count)
            }
            log("CarLife 有线：\(eventSplit ? "事件分写" : "分写") 外头8字节单独write + body分块≤4096（共\(data.count)字节）")
        } else {
            outbound.append(data); outboundBytes += data.count
        }
        while outboundBytes > 8 * 1024 * 1024, outbound.count > 1 {
            outboundBytes -= outbound.removeFirst().count
        }
        flush()
    }

    /// 1.6.4 C: schedule exactly one write on the next main-loop turn;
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
                guard self.running, let output = self.eaSession?.outputStream,
                      output.hasSpaceAvailable, let head = self.outbound.first else { return }
                let chunk = Data(head.prefix(65536))
                let written = chunk.withUnsafeBytes { output.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: chunk.count) }
                if head.count <= 2048 {
                    self.log("CarLife 有线：实验C main每轮一写 write 返回 \(written)/\(chunk.count) 字节 队列余 \(self.outbound.count) 帧/\(self.outboundBytes) 字节")
                }
                if written > 0 {
                    self.outboundBytes -= written
                    if written == head.count { self.outbound.removeFirst() }
                    else { self.outbound[0] = head.dropFirst(written) }
                }
                if !self.outbound.isEmpty { self.scheduleOXMainWrite() }
            }
        }
    }

    private func flush(fromEvent: Bool = false) {
        if oxMainLoopOn { scheduleOXMainWrite(); return }
        guard let output = eaSession?.outputStream, output.hasSpaceAvailable else { return }
        let eventSplit = UserDefaults.standard.bool(forKey: "duylDiagAutoMatrix")
            && UserDefaults.standard.bool(forKey: "duylDiagEffectiveEventSplitWrite")
        if eventSplit {
            // Combo B: enqueue may release the first piece; every further
            // piece waits for its own hasSpaceAvailable callback, so the
            // 8-byte outer header and the inner frame land in separate
            // callbacks. Partial writes keep the remainder for next event.
            if eventSplitAwaitingSpace, !fromEvent { return }
            eventSplitAwaitingSpace = false
            guard let head = outbound.first else { return }
            let written = head.withUnsafeBytes { output.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: head.count) }
            log("CarLife 有线：事件分写 write 返回 \(written)/\(head.count) 字节（\(fromEvent ? "hasSpace回调" : "入队首片")）队列余 \(outbound.count) 片/\(outboundBytes) 字节")
            if written > 0 {
                outboundBytes -= written
                if written == head.count { outbound.removeFirst() } else { outbound[0] = head.dropFirst(written) }
            }
            eventSplitAwaitingSpace = !outbound.isEmpty
            return
        }
        eventSplitAwaitingSpace = false
        // 1.7.0 Baidu single-buffer write: one NSMutableData-style
        // buffer; on hasSpaceAvailable write the whole buffer in a
        // loop, deleting written bytes (partial remainder stays as
        // the single buffer head). Unlike 1.5.4 merge-write this
        // also applies to a single queued frame and keeps draining
        // while hasSpaceAvailable, never per-frame writes.
        let dflt = UserDefaults.standard
        // 1.7.1: manual Crelay preset sets baiduMode=5 (type table)
        // plus split-write; single-buffer must not merge the split
        // pieces back together.
        let splitOn = dflt.bool(forKey: "duylDiagAutoMatrix")
            ? dflt.bool(forKey: "duylDiagEffectiveSplitWrite")
            : dflt.bool(forKey: "duylDiagSplitWrite")
        let singleBuffer = !splitOn && (dflt.bool(forKey: "duylDiagAutoMatrix")
            ? dflt.bool(forKey: "duylDiagEffectiveSingleBuffer")
            : (1...5).contains(dflt.integer(forKey: "duylDiagBaiduMode")))
        if singleBuffer, !outbound.isEmpty {
            var buffer = outbound.reduce(into: Data()) { $0.append($1) }
            outbound = [buffer]
            while !buffer.isEmpty, output.hasSpaceAvailable {
                let written = buffer.withUnsafeBytes { output.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: buffer.count) }
                log("CarLife 有线：百度单缓冲write 返回 \(written)/\(buffer.count) 字节 hasSpace=\(output.hasSpaceAvailable)")
                if written <= 0 { break }
                outboundBytes -= written
                buffer = Data(buffer.dropFirst(written))
                outbound = buffer.isEmpty ? [] : [buffer]
            }
            return
        }
        // 1.5.4 matrix merge-write: combine queued whole EA frames into one write().
        if UserDefaults.standard.bool(forKey: "duylDiagEffectiveMergeWrite"), !UserDefaults.standard.bool(forKey: "duylDiagEffectiveSplitWrite"), !UserDefaults.standard.bool(forKey: "duylDiagEffectiveEventSplitWrite"), !UserDefaults.standard.bool(forKey: "duylDiagEffectiveDualOuter"), outbound.count > 1 {
            let merged = outbound.reduce(into: Data()) { $0.append($1) }
            let written = merged.withUnsafeBytes { output.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: merged.count) }
            log("CarLife 有线：E1 合并write 返回 \(written)/\(merged.count) 字节（\(outbound.count) 帧）")
            if written > 0 {
                outboundBytes -= written
                var rest = merged.dropFirst(written)
                outbound = rest.isEmpty ? [] : [Data(rest)]
                if rest.isEmpty { return }
            } else { return }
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
                firstBytesLogged = true; reopenAttempts = 0; noFirstPacketCount = 0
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
            guard [1, 2, 3, 5, 6].contains(channel), innerLength >= 8, innerLength <= 0x800000 else { // Crelay take dispatch+cap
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
                log("CarLife 有线：收 ch\(message.channel) id=\(message.id) len=\(message.payload.count)")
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

extension WiredCarLifeOutput: StreamDelegate {
    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            switch eventCode {
            case .openCompleted:
                self.streamOpenCompleted = true
                self.log("CarLife 有线：流 openCompleted（\(aStream === self.eaSession?.inputStream ? "input" : aStream === self.eaSession?.outputStream ? "output" : "?")）")
                if aStream === self.eaSession?.outputStream, let mode = self.pendingPreHandshakeMode {
                    self.pendingPreHandshakeMode = nil
                    self.session?.sendPreHandshake(mode: mode)
                    self.log("CarLife 有线：预发模式 \(mode) 已在流 open 后发送")
                }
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
        // EA multiplex wrap: [BE32 channel][BE32 inner length] + standard frame.
        // Confirmed byte-identical to Crelay WiredCarLifeFraming.encode (1.5.5).
        // Diagnostic variants (default off): bare inner frame, outer length
        // including the outer header itself, inner header widened to 12 bytes.
        let d = UserDefaults.standard
        let matrix = d.bool(forKey: "duylDiagAutoMatrix")
        func flag(_ manual: String, _ effective: String) -> Bool {
            d.bool(forKey: matrix ? effective : manual)
        }
        var inner = data
        if flag("duylDiagInner12", "duylDiagEffectiveInner12"), channel == 1 || channel == 6, data.count >= 8 {
            var widened = Data()
            for value in [UInt32(max(0, data.count - 8)), UInt32(data[2]) << 8 | UInt32(data[3])] {
                withUnsafeBytes(of: value.bigEndian) { widened.append(contentsOf: $0) }
            }
            widened.append(data.dropFirst(4))
            inner = widened
        }
        if flag("duylDiagNoOuter", "duylDiagEffectiveNoOuter") { owner?.enqueue(inner); return }
        func wrap(_ body: Data) -> Data {
            let declared = body.count + (flag("duylDiagOuterLenPlus8", "duylDiagEffectiveOuterLenPlus8") ? 8 : 0)
            var wrapped = Data(capacity: body.count + 8)
            for value in [UInt32(channel), UInt32(declared)] {
                withUnsafeBytes(of: value.bigEndian) { wrapped.append(contentsOf: $0) }
            }
            wrapped.append(body)
            return wrapped
        }
        // 1.6.4 I 双外帧拆分 dual-outer-frame (github-similar VW Tharu XR): some HU
        // stacks assemble by outer-frame boundary; send inner header and
        // payload as two outer frames. Header 8B on ch1/6, 12B on ch2/3
        // (12B also when inner12 widening applied). Empty payload sends
        // the header frame only (no zero-length payload frame).
        if flag("duylDiagDualOuter", "duylDiagEffectiveDualOuter") {
            let headerLen = (channel == 1 || channel == 6) && !flag("duylDiagInner12", "duylDiagEffectiveInner12") ? 8 : 12
            if inner.count > headerLen {
                owner?.enqueue(wrap(Data(inner.prefix(headerLen))))
                owner?.enqueue(wrap(Data(inner.dropFirst(headerLen))))
                return
            }
        }
        owner?.enqueue(wrap(inner))
    }
    func close() {}
}


extension WiredCarLifeOutput: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        queue.async { [weak self] in
            self?.log("CarLife 有线：蓝牙外设管理器状态 \(peripheral.state.rawValue)")
        }
    }
}
