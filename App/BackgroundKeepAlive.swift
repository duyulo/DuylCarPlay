import AVFoundation
#if os(iOS)
import UIKit
import CallKit
#endif

/// Keeps CarWithin running after the user leaves the app or locks the phone.
///
/// iOS suspends a backgrounded app about 10 seconds after it stops doing declared background
/// work, which kills the CarPlay session, the browser receiver and every socket. CarPlay audio
/// only runs while the iPhone actually plays sound, and Picture in Picture is not shown on the
/// lock screen. Looping silent audio counts as playback for the `audio` background mode.
///
/// It starts in the foreground before requesting CarPlay and stays active for the session.
/// Waiting for the app to resign active can fail once the virtual CarAudio route is selected.
/// It uses `AVAudioPlayer` rather than a second
/// `AVAudioEngine`: an extra engine that restarted on configuration changes stalled every CarPlay
/// audio stream SETUP for ~8 s and broke the connection. It never changes an audio session
/// category that CarPlay audio or PiP has already chosen.
///
/// The shared audio session is the weak point: when the last CarPlay audio stream ends (a
/// navigation prompt, paused music) `CarPlayAudio` used to deactivate the session, which also
/// stopped this player, and the app was suspended ~10 s later. `CarPlayAudio` now checks
/// `holdsAudioSession` before deactivating, and a watchdog restarts the player if anything
/// else stops it.
final class BackgroundKeepAlive {
    private var player: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: Timer?
    private var restarts = 0
    // isRunning 表示监测已启用，实际播放状态单独读取，避免中断后误报。
    private(set) var isRunning = false
    private var interrupted = false
    var isPlaying: Bool { player?.isPlaying == true }
    /// 1.10.22: while CarPlay is streaming, revive must not touch the shared
    /// audio session (setCategory/setActive/player.play): both 2026-12-18
    /// freezes followed a revive within a second, then the event channel
    /// closed and video/feedback stopped while EA heartbeat/touch lived.
    private static var carPlayActiveFlag = false
    var carPlayActive: Bool {
        get { Self.lock.lock(); defer { Self.lock.unlock() }; return Self.carPlayActiveFlag }
        set {
            Self.lock.lock(); let was = Self.carPlayActiveFlag
            Self.carPlayActiveFlag = newValue; Self.lock.unlock()
            // GPT质检: 退出活跃期立即检查恢复静音循环,
            // 不等2s watchdog(PiP失效后无兜底窗口)。
            if was, !newValue {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.carPlayActive, self.isRunning, self.player?.isPlaying != true else { return }
                    self.revive(reason: CWL("退出CarPlay活跃期"))
                }
            }
        }
    }
    private var reviveSkips = 0
    var onLog: ((String) -> Void)?

    private static let lock = NSLock()
    private static var holding = false
    /// True while the keep-alive needs the shared audio session active. Read from any queue.
    static var holdsAudioSession: Bool {
        lock.lock(); defer { lock.unlock() }
        return holding
    }
    private static func setHolding(_ value: Bool) { lock.lock(); holding = value; lock.unlock() }
    /// QC TOCTOU: run body only if keep-alive not holding,
    /// holding lock across check+body so start() cannot
    /// interleave between check and setActive(false).
    static func performIfNotHolding(_ body: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard !holding else { return }
        body()
    }

    @discardableResult
    func start() -> Bool {
        guard !isRunning else { return isPlaying }
        Self.setHolding(true)
        if !carPlayActive && !play(reason: nil) { Self.setHolding(false); return false }
        isRunning = true; restarts = 0
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                self.interrupted = type == .began
                self.onLog?("[KEEPALIVE] 音频中断=\(self.interrupted)，播放器运行=\(self.isPlaying)")
                if !self.interrupted { self.revive(reason: CWL("音频中断结束")) }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                // Every player is invalid after a media services reset; build a new one.
                self?.player = nil
                self?.interrupted = false
                self?.revive(reason: CWL("系统媒体服务重置"))
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.isRunning, self.player?.isPlaying != true else { return }
                self.revive(reason: CWL("音频路由变化"))
            }
        ]
        // Catches every other way the player can be stopped (session deactivated, category change).
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.isRunning, self.player?.isPlaying != true else { return }
            self.revive(reason: CWL("检测到静音播放已停止"))
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
        onLog?(isPlaying ? CWL("后台保持已开启") : "[KEEPALIVE] 已开启监测，投屏活跃，暂不启动播放器")
        return isPlaying
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false; interrupted = false; reviveSkips = 0
        Self.setHolding(false)
        watchdog?.invalidate(); watchdog = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        player?.stop()
        player = nil
        // QC: never disturb shared session while streaming.
        if !carPlayActive { CarPlayAudio.endMediaSession() }
        onLog?(CWL("后台保持已关闭"))
    }

    func recoverBetweenProjections() {
        guard !isPlaying, !interrupted else { return }
        #if os(iOS)
        guard !CXCallObserver().calls.contains(where: { !$0.hasEnded }) else { return }
        #endif
        carPlayActive = false
        defer { carPlayActive = true }
        if isRunning { revive(reason: "投屏已停止，准备重连") }
        else { start() }
    }

    private func revive(reason: String) {
        guard isRunning, !interrupted, !isPlaying else { return }
        if carPlayActive {
            reviveSkips += 1
            // CarPlay 活跃期不触碰共享 AVAudioSession，也不重建静音播放器。
            // 历史上 play-only 恢复后约 1–2 秒会关闭事件通道；活跃流由
            // CarPlayAudio 自己持有音频会话，保活只记录跳过原因。
            if reviveSkips <= 3 || reviveSkips % 10 == 0 {
                onLog?("[KEEPALIVE] CarPlay活跃期跳过静音播放器恢复，保护事件通道（\(reason)，第\(reviveSkips)次）")
            }
            return
        }
        restarts += 1
        let ok = play(reason: reason)
        if restarts <= 3 || restarts % 10 == 0 {
            onLog?(ok ? CWL("后台保持已恢复（{1}，第 {2} 次）", [String(describing: reason), String(describing: restarts)]) : CWL("后台保持恢复失败（{1}）", [String(describing: reason)]))
        }
    }

    private func play(reason: String?) -> Bool {
        // QC: unified ban, all entry points.
        if carPlayActive || interrupted { return isPlaying }
        do {
            let session = AVAudioSession.sharedInstance()
            if reason == nil {
                onLog?(CWL("后台保持准备：类别 {1}，模式 {2}，选项 {3}，路由 {4}", [String(describing: session.category.rawValue), String(describing: session.mode.rawValue), String(describing: session.categoryOptions.rawValue), String(describing: session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","))]))
            }
            if session.category != .playback && session.category != .playAndRecord {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            } else if session.category == .playback && !session.categoryOptions.contains(.mixWithOthers) {
                // CarPlay playback may have selected this category without mixing. Silent
                // keep-alive must not request exclusive audio focus from the source iPhone.
                try session.setCategory(.playback, mode: session.mode,
                                        options: session.categoryOptions.union(.mixWithOthers))
            }
            try session.setActive(true)
            let player = try player ?? AVAudioPlayer(data: Self.silentWAV)
            player.numberOfLoops = -1
            player.volume = 0
            self.player = player
            guard player.play() else {
                self.player = nil
                if reason == nil {
                    onLog?(CWL("后台保持开启失败：系统拒绝播放（类别 {1}，模式 {2}，选项 {3}，路由 {4}）", [String(describing: session.category.rawValue), String(describing: session.mode.rawValue), String(describing: session.categoryOptions.rawValue), String(describing: session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","))]))
                }
                return false
            }
            return true
        } catch {
            if reason == nil { onLog?(CWL("后台保持开启失败：{1}", [String(describing: error.localizedDescription)])) }
            return false
        }
    }

    /// One second of 8 kHz mono 16-bit silence.
    private static let silentWAV: Data = {
        let rate: UInt32 = 8_000, samples = rate
        let dataBytes = samples * 2
        var wav = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes); wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        wav.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        wav.append(Data(count: Int(dataBytes)))
        return wav
    }()

    deinit { stop() }
}
