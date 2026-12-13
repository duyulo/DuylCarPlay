import Foundation

/// One worker drives the instrument side of one CarPlay source. The receiver may cancel
/// concurrently. Socket readers and the opening watchdog only terminate their own pair.
final class Kove450RRRecovery: @unchecked Sendable {
    typealias Failure = Kove450RRConnection.Failure
    enum Availability {
        case ready, noWiFi, configurationChanged, sourceEnded
        var reason: Failure.Reason? {
            switch self {
            case .ready: return nil
            case .noWiFi: return .pathUnavailable
            case .configurationChanged: return .configurationChanged
            case .sourceEnded: return .sourceEnded
            }
        }
    }
    struct Policy {
        var delays: [TimeInterval] = [1, 3, 5]
        var window: TimeInterval = 30
        var opening: TimeInterval = 10
        var stableStreaming: TimeInterval = 60
        var maximumWriteGap = Kove450RRConnection.writeTimeout
    }
    struct Exhausted: LocalizedError {
        var errorDescription: String? { CWL("仪表连接恢复失败，请重新启动 CarPlay。") }
    }

    // The UI locks these settings while running. Also detect edits to the saved selection
    // or either port while disconnected. Never redirect a recovery to a different endpoint.
    static func context(local: String, defaults: UserDefaults = .standard,
                        wifiAddress: @escaping () -> String?, sourceCurrent: @escaping () -> Bool) -> () -> Availability {
        let key = "motorcycleIP-" + MotorcycleProfile.kove450RRManIsland2.rawValue
        func saved() -> [String?] {
            [defaults.string(forKey: key), defaults.string(forKey: key + "-videoPort"),
             defaults.string(forKey: key + "-controlPort")]
        }
        let original = saved(), mode = defaults.object(forKey: "headUnitOutputV2") as? Int
        return {
            guard sourceCurrent() else { return .sourceEnded }
            guard saved() == original, defaults.object(forKey: "headUnitOutputV2") as? Int == mode else {
                return .configurationChanged
            }
            guard let address = wifiAddress() else { return .noWiFi }
            return address == local ? .ready : .configurationChanged
        }
    }

    private let local: String, target: String
    private let videoPort: UInt16, controlPort: UInt16
    private let policy: Policy
    private let context: (() -> Availability)?
    private let log: (String) -> Void
    private let condition = NSCondition()
    private var connection: Kove450RRConnection
    private var cancelled = false

    // Only the output worker changes these values, including first-AU admission.
    private var generation = 1
    private var attempts = 0
    private var episode: TimeInterval?
    private var streamingSince: TimeInterval?
    private var lastWrite: TimeInterval?
    private var attemptBegan = Kove450RRConnection.elapsed
    private var projected = false
    private(set) var needsOpeningPicture = true
    var waitingForRecoveryPicture: Bool { episode != nil }

    init(local: String, target: String, videoPort: UInt16, controlPort: UInt16, policy: Policy,
         context: (() -> Availability)?, log: @escaping (String) -> Void) {
        self.local = local; self.target = target; self.videoPort = videoPort; self.controlPort = controlPort
        self.policy = policy; self.context = context; self.log = log
        connection = Kove450RRConnection(log: log)
    }

    private var now: TimeInterval { Kove450RRConnection.elapsed }
    func start() throws -> (Int, Int) {
        attemptBegan = now
        do {
            return try connection.start(local: local, target: target, videoPort: videoPort, controlPort: controlPort)
        } catch {
            if let cause = connection.termination { log("KOVE450RR gen=1 ended \(cause.diagnostic)") }
            throw error
        }
    }

    func close(reason: String = "output finished") {
        condition.lock()
        guard !cancelled else { condition.unlock(); return }
        cancelled = true
        let old = connection, id = generation
        condition.broadcast(); condition.unlock()
        old.close()
        log("KOVE450RR gen=\(id) stopped: \(reason)")
    }

    private func install(_ next: Kove450RRConnection) throws {
        condition.lock(); defer { condition.unlock() }
        guard !cancelled else { throw TailingError.closed }
        try connection.retireForRecovery()
        connection = next
        generation += 1
    }

    private func checkForStopCommand() throws {
        if connection.termination?.reason == .stopCommand { try connection.checkHealth() }
    }

    private func waitForRoute(after delay: TimeInterval, until expiry: TimeInterval,
                              context: () -> Availability) throws {
        let earliest = now + delay
        var reportedMissingWiFi = false
        while true {
            try checkForStopCommand()
            let route = context()
            if let reason = route.reason, route != .noWiFi {
                let cause = Failure(channel: .opening, reason: reason)
                log("KOVE450RR gen=\(generation) recovery cancelled \(cause.diagnostic)")
                throw cause
            }
            if route == .noWiFi && !reportedMissingWiFi {
                log("KOVE450RR recovery waiting for Wi-Fi")
                reportedMissingWiFi = true
            }
            condition.lock()
            if cancelled { condition.unlock(); throw TailingError.closed }
            let time = now
            if time >= expiry { condition.unlock(); throw exhausted("deadline") }
            if time >= earliest && route == .ready { condition.unlock(); return }
            let next = time < earliest ? min(earliest, expiry) : expiry
            _ = condition.wait(until: Date(timeIntervalSinceNow: min(0.25, next - time)))
            condition.unlock()
        }
    }

    private func exhausted(_ reason: String) -> Exhausted {
        log("KOVE450RR gen=\(generation) recovery exhausted reason=\(reason) attempts=\(attempts)")
        return Exhausted()
    }

    func checkHealth(suspendInput: () -> Void, resumeInput: () -> Void,
                     requestKeyframe: () -> Void, state: (String) -> Void) throws {
        while true {
            do { try connection.checkHealth(); return }
            catch {
                let detected = now
                let cause = connection.termination ?? Failure.classify(error, on: .video)
                log("KOVE450RR gen=\(generation) ended \(cause.diagnostic)")
                try checkForStopCommand()
                guard let context, projected, cause.retryable else { throw error }
                connection.close()
                // Invalidate even if the previous attempt failed after its OK.
                suspendInput()
                let start = episode ?? detected
                if episode == nil { state(CWL("仪表连接中断，正在自动恢复…")) }
                episode = start
                streamingSince = nil
                lastWrite = nil
                needsOpeningPicture = true
                let expiry = start + policy.window
                guard now < expiry else { throw exhausted("deadline") }
                guard attempts < policy.delays.count else { throw exhausted("attempt limit") }
                let delay = policy.delays[attempts]
                attempts += 1
                log("KOVE450RR recovery attempt=\(attempts)/\(policy.delays.count) delay=\(delay)s")
                try waitForRoute(after: delay, until: expiry, context: context)
                state(CWL("正在重新连接仪表（{1}/{2}）…", [String(attempts), String(policy.delays.count)]))
                let next = Kove450RRConnection(log: log)
                try install(next)
                attemptBegan = now
                next.watchOpening(until: min(expiry, attemptBegan + policy.opening)) { context().reason }
                do {
                    _ = try next.start(local: local, target: target, videoPort: videoPort, controlPort: controlPort,
                                       singleAttempt: true)
                    try next.checkHealth()
                } catch {
                    // start/checkHealth recorded the first terminal cause on this instance.
                    continue
                }
                log("KOVE450RR gen=\(generation) handshake=OK attempt=\(attempts); requesting fresh source IDR")
                state(CWL("仪表已重新连接，等待 CarPlay 画面…"))
                resumeInput()
                requestKeyframe()
                return
            }
        }
    }

    func send(_ data: Data, milliseconds: UInt32, ifCurrent: () -> Bool) throws -> Bool {
        // For the first recovered AU, also recheck the lease, saved endpoint and Wi-Fi
        // immediately before socket admission and before reporting success.
        func current() -> Bool { ifCurrent() && (episode == nil || context?() == .ready) }
        let sent: Bool
        do {
            sent = try connection.send(data, milliseconds: milliseconds,
                                       requireOpeningPicture: needsOpeningPicture, ifCurrent: current)
        } catch {
            // The worker consumes the recorded terminal reason on its next iteration.
            if context != nil, projected, connection.termination != nil { return false }
            throw error
        }
        guard sent, current() else { return false }
        let time = now
        if needsOpeningPicture {
            guard connection.finishOpening() else { return false }
            let elapsed = Int((time - attemptBegan) * 1000)
            let recovery = episode.map { " recoveryMs=\(Int((time - $0) * 1000))" } ?? ""
            log("KOVE450RR gen=\(generation) first SPS/PPS/IDR AU written in \(elapsed)ms\(recovery)")
            projected = true; needsOpeningPicture = false; streamingSince = time; episode = nil
        } else if attempts > 0 {
            if let lastWrite, time - lastWrite > policy.maximumWriteGap { streamingSince = time }
            if let streamingSince, time - streamingSince >= policy.stableStreaming {
                attempts = 0
                log("KOVE450RR stable stream; renewed recovery budget")
            }
        }
        lastWrite = time
        return true
    }
}
