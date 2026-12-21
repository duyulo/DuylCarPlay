import AVFoundation
#if os(iOS)
import UIKit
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
    private(set) var isRunning = false
    /// 1.10.22: while CarPlay is streaming, revive must not touch the shared
    /// audio session (setCategory/setActive/player.play): both 2026-12-18
    /// freezes followed a revive within a second, then the event channel
    /// closed and video/feedback stopped while EA heartbeat/touch lived.
    private static var carPlayActiveFlag = false
    var carPlayActive: Bool {
        get { Self.lock.lock(); defer { Self.lock.unlock() }; return Self.carPlayActiveFlag }
        set { Self.lock.lock(); Self.carPlayActiveFlag = newValue; Self.lock.unlock() }
    }
    private var reviveSkips = 0
    private var lastPlayOnlyAt = -1000.0
    private var lastPlayOnlySkipLogAt = -1000.0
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
        guard !isRunning else { return true }
        Self.setHolding(true)
        guard play(reason: nil) else { Self.setHolding(false); return false }
        isRunning = true; restarts = 0
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
                // Resume whether or not iOS sets shouldResume: staying silent means being suspended.
                self?.revive(reason: CWL("音频中断结束"))
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                // Every player is invalid after a media services reset; build a new one.
                self?.player = nil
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
        onLog?(CWL("后台保持已开启"))
        return true
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        Self.setHolding(false)
        watchdog?.invalidate(); watchdog = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        player?.stop()
        player = nil
        CarPlayAudio.endMediaSession()
        onLog?(CWL("后台保持已关闭"))
    }

    private func revive(reason: String) {
        guard isRunning else { return }
        if carPlayActive {
            // 1.10.24: play-only revive withdrawn. 2026-12-20 log:
            // play=true at 18:55:10.950 -> event channel closed
            // 18:55:12.235; play=true 18:59:15.924 -> closed
            // 18:59:16.024 (USB/EA heartbeat still alive). GPT
            // gpt-6.2-astra + Gemini consensus: never touch the
            // shared AVAudioSession (incl. player.play) while
            // CarPlay streams; long-run relies on PiP/background
            // lifecycle + event-channel auto-restart watchdog.
            // 1.10.25: full skip left no background audio
            // credential; event channel closed ~5-7 min after
            // backgrounding (2026-12-21 08:47/08:54, EA
            // heartbeat alive). Play-only revive ONLY when
            // app background + no CarPlay audio stream
            // playing + session compatible + 60s throttle;
            // never setCategory/setActive. GPT+Gemini
            // consensus direction, invented frames rejected.
            #if os(iOS)
            let bg = UIApplication.shared.applicationState == .background
            #else
            let bg = false
            #endif
            let now = ProcessInfo.processInfo.systemUptime
            if bg,
               now - lastPlayOnlyAt >= 60 {
                // QC: mediaServicesWereReset nils player;
                // rebuild silent player play-only, never
                // setCategory/setActive here.
                if player == nil {
                    player = try? AVAudioPlayer(data: Self.silentWAV)
                    player?.numberOfLoops = -1; player?.volume = 0
                }
                guard let player else { return }
                // Compatibility re-checked inside the idle
                // critical section, adjacent to play (QC).
                guard let ok = CarPlayAudio.performIfIdleAudio({
                    let session = AVAudioSession.sharedInstance()
                    guard (session.category == .playback || session.category == .playAndRecord),
                          session.categoryOptions.contains(.mixWithOthers) else { return false }
                    return player.play()
                }) else {
                    // Throttle skip log (watchdog every 2s).
                    if now - lastPlayOnlySkipLogAt >= 60 {
                        lastPlayOnlySkipLogAt = now
                        onLog?("[KEEPALIVE] play-only跳过：有音频流（\(reason)）")
                    }
                    return
                }
                lastPlayOnlyAt = now
                onLog?("[KEEPALIVE] CarPlay活跃期play-only恢复（后台无音频流，\(reason)，play=\(ok) isPlaying=\(player.isPlaying)）")
                return
            }
            reviveSkips += 1
            if reviveSkips <= 3 || reviveSkips % 10 == 0 {
                onLog?("[KEEPALIVE] CarPlay活跃期跳过后台保持恢复（\(reason)，第\(reviveSkips)次），不改音频会话")
            }
            return
        }
        restarts += 1
        let ok = play(reason: reason)
        // Log the first few and then every 10th so a flapping session cannot flood the log.
        if restarts <= 3 || restarts % 10 == 0 {
            onLog?(ok ? CWL("后台保持已恢复（{1}，第 {2} 次）", [String(describing: reason), String(describing: restarts)]) : CWL("后台保持恢复失败（{1}）", [String(describing: reason)]))
        }
    }

    private func play(reason: String?) -> Bool {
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
