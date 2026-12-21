import AVFoundation
import AVKit
import UIKit

/// Coordinates system Picture in Picture for the live CarPlay sample-buffer layer.
/// PiP is intentionally view-only; UIKit cannot receive arbitrary touches inside the system PiP window.
final class CarPlayPictureInPicture: NSObject {
    private let surface: H264Surface
    private var controller: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var startDeadline: DispatchWorkItem?
    private var stopFallback: DispatchWorkItem?
    private var playbackHeartbeat: Timer?
    private var stopCompletions: [() -> Void] = []
    private var stopPending = false
    private var restoreAfterStop = false
    private var presentedSource = false
    private var waitingForReadiness = false
    private var awaitingSystemStart = false
    private var acceptsStarts = true
    private var autoWanted = false
    /// Set after a session ends or a start fails. The controller and its content source are
    /// rebuilt on the next start; reusing a controller after the sample-buffer layer was flushed,
    /// re-parented or left inactive is what makes a second PiP start silently fail.
    private var needsRebuild = false
    private(set) var isStarting = false
    var isActive: Bool { controller?.isPictureInPictureActive == true }
    var canKeepSessionInBackground: Bool { isStarting || isActive || awaitingSystemStart }
    var onLog: ((String) -> Void)?
    var onFailure: (() -> Void)?
    var onStopped: (() -> Void)?
    var onRestore: (() -> Void)?

    init(surface: H264Surface) {
        self.surface = surface
        super.init()
        if #available(iOS 17.4, *) {
            NotificationCenter.default.addObserver(self, selector: #selector(sourceReadinessChanged(_:)),
                name: .AVSampleBufferDisplayLayerReadyForDisplayDidChange, object: nil)
        }
    }

    deinit {
        playbackHeartbeat?.invalidate(); playbackHeartbeat = nil
        NotificationCenter.default.removeObserver(self)
        stopFallback?.cancel()
        if controller?.isPictureInPictureActive == true { controller?.stopPictureInPicture() }
        controller?.delegate = nil
        controller?.contentSource = nil
        controller = nil
    }

    @objc private func sourceReadinessChanged(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, note.object as? AVSampleBufferDisplayLayer === self.surface.pictureInPictureLayer else { return }
            self.controller?.invalidatePlaybackState()
            self.sourceMayBeReady()
        }
    }

    /// Called when the sample-buffer layer starts receiving content again. AVKit caches the
    /// playable time range; without this a PiP window can stay on a loading indicator.
    func contentDidChange() {
        guard let controller, controller.isPictureInPictureActive else { return }
        controller.invalidatePlaybackState()
    }

    /// 1.10.28: PiP is the background credential (OpenXPlay
    /// BackgroundRunner/PiP规格, GPT方案). Keep AVKit
    /// playback state fresh while live so system does not
    /// treat PiP as paused/stale and suspend the app.
    private func startPlaybackHeartbeat() {
        playbackHeartbeat?.invalidate()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            guard let self, let controller = self.controller,
                  controller.isPictureInPictureActive else { return }
            controller.invalidatePlaybackState()
        }
        RunLoop.main.add(timer, forMode: .common)
        playbackHeartbeat = timer
    }

    private func makeController() -> AVPictureInPictureController? {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return nil }
        // The audio session must be active before AVKit creates the controller on several iOS
        // releases; creating it in viewDidLoad (before any playback) made PiP unreliable.
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: surface.pictureInPictureLayer,
            playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = autoWanted
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.controller?.invalidatePlaybackState()
                self.sourceMayBeReady()
            }
        }
        return controller
    }

    private func ensureController() -> AVPictureInPictureController? {
        if needsRebuild {
            guard controller?.isPictureInPictureActive != true else { return controller }
            discardController()
            needsRebuild = false
        }
        if controller == nil { controller = makeController() }
        return controller
    }

    private func discardController() {
        possibleObservation = nil
        guard let controller else { return }
        controller.delegate = nil
        controller.contentSource = nil
        self.controller = nil
    }

    func setAutomatic(_ enabled: Bool) {
        autoWanted = enabled
        if enabled && !stopPending { acceptsStarts = true }
        if enabled {
            guard !stopPending, let controller = ensureController() else { return }
            prepareAudioSession()
            controller.canStartPictureInPictureAutomaticallyFromInline = true
        } else {
            controller?.canStartPictureInPictureAutomaticallyFromInline = false
        }
    }

    /// iOS owns the Home gesture transition. Allow its delegate callbacks to arrive before
    /// deciding whether a session without silent audio can survive in the background.
    func awaitAutomaticStart() {
        guard !stopPending, autoWanted, ensureController() != nil,
              !isStarting, !isActive, !awaitingSystemStart else { return }
        waitingForReadiness = false
        awaitingSystemStart = true
        setStartDeadline(after: 4, message: CWL("iOS 未自动开启画中画，请检查系统的自动画中画设置"))
    }

    func returnedToForeground() {
        guard awaitingSystemStart else { return }
        awaitingSystemStart = false
        cancelStartDeadline()
    }

    func cancelPendingStart() {
        // Do not interrupt a start that AVKit has already begun; its delegate callbacks own that
        // state. Clear both pre-start waits (including a pending automatic start).
        guard !isStarting, waitingForReadiness || awaitingSystemStart else { return }
        clearStartState()
    }

    @discardableResult
    func start() -> Bool {
        guard !stopPending else { return false }
        guard let controller = ensureController() else {
            onLog?(CWL("当前设备不支持系统画中画"))
            return false
        }
        guard !isActive, !isStarting, !waitingForReadiness, !awaitingSystemStart else {
            onLog?(CWL("画中画启动被忽略：活动={1}，启动中={2}，等待就绪={3}，等待系统={4}", [String(describing: isActive), String(describing: isStarting), String(describing: waitingForReadiness), String(describing: awaitingSystemStart)]))
            return true
        }
        onLog?(CWL("请求画中画：图层就绪={1}，系统允许={2}，App={3}", [String(describing: surface.isReadyForPictureInPicture), String(describing: controller.isPictureInPicturePossible), String(describing: UIApplication.shared.applicationState.rawValue)]))
        acceptsStarts = true
        prepareAudioSession()
        waitingForReadiness = true
        setStartDeadline(after: 6, message: CWL("画中画未就绪：系统尚未允许启动或首帧未渲染"))
        sourceMayBeReady()
        return true
    }

    func sourceMayBeReady() {
        guard waitingForReadiness, let controller, surface.isReadyForPictureInPicture,
              controller.isPictureInPicturePossible, UIApplication.shared.applicationState == .active else { return }
        waitingForReadiness = false
        isStarting = true
        setStartDeadline(after: 4, message: CWL("系统画中画 4 秒内没有启动"))
        controller.startPictureInPicture()
    }

    private func prepareAudioSession() {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback && session.category != .playAndRecord {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try session.setActive(true)
        } catch {
            onLog?(CWL("画中画音频会话准备失败：{1}", [String(describing: error.localizedDescription)]))
        }
        #endif
    }

    private func setStartDeadline(after delay: TimeInterval, message: String) {
        cancelStartDeadline()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isActive else { return }
            let wasStarting = self.isStarting
            self.clearStartState()
            // The controller never produced a delegate callback. Rebuild it next time instead of
            // retrying the same possibly-stale content source.
            if wasStarting { self.needsRebuild = true }
            self.onLog?(message)
            self.onFailure?()
        }
        startDeadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelStartDeadline() {
        startDeadline?.cancel()
        startDeadline = nil
    }

    private func clearStartState() {
        waitingForReadiness = false
        awaitingSystemStart = false
        isStarting = false
        cancelStartDeadline()
    }

    func stop() {
        stop(completion: {})
    }

    /// Stop PiP. The completion runs after AVKit's didStop (or after a bounded fallback), so the
    /// caller can safely flush/re-parent the sample-buffer layer without racing AVKit.
    func stop(completion: @escaping () -> Void) {
        onLog?(CWL("停止画中画：活动={1}，启动中={2}，等待就绪={3}，等待系统={4}", [String(describing: isActive), String(describing: isStarting), String(describing: waitingForReadiness), String(describing: awaitingSystemStart)]))
        acceptsStarts = false
        autoWanted = false
        // A start may be in flight even though isPictureInPictureActive is still false. Ask AVKit
        // to stop it and wait for didStop/fallback instead of detaching the content source under it.
        if stopPending {
            stopCompletions.append(completion)
            return
        }
        let wasStarting = isStarting || awaitingSystemStart
        clearStartState()
        guard let controller else {
            completion()
            return
        }
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        guard controller.isPictureInPictureActive || wasStarting else {
            discardController()
            completion()
            return
        }
        stopPending = true
        stopCompletions.append(completion)
        let work = DispatchWorkItem { [weak self, weak controller] in
            guard let self, let controller, self.controller === controller, self.stopPending else { return }
            self.finishStop()
        }
        stopFallback = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
        controller.stopPictureInPicture()
    }

    private func finishStop() {
        playbackHeartbeat?.invalidate(); playbackHeartbeat = nil
        clearStartState()
        needsRebuild = true
        stopPending = false
        stopFallback?.cancel()
        stopFallback = nil
        let completions = stopCompletions
        stopCompletions.removeAll()
        discardController()
        if presentedSource {
            presentedSource = false
            surface.replacePictureInPictureLayer()
            onLog?("画中画关闭后已重建本机显示层")
        }
        let shouldRestore = restoreAfterStop
        restoreAfterStop = false
        if shouldRestore { onRestore?() }
        completions.forEach { $0() }
        if autoWanted {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.autoWanted, !self.stopPending else { return }
                self.setAutomatic(true)
            }
        }
    }

}

extension CarPlayPictureInPicture: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard controller === pictureInPictureController, acceptsStarts else { return }
        waitingForReadiness = false
        awaitingSystemStart = false
        isStarting = true
        setStartDeadline(after: 4, message: CWL("系统画中画 4 秒内没有启动"))
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard controller === pictureInPictureController else { return }
        presentedSource = true
        clearStartState()
        startPlaybackHeartbeat()
        guard acceptsStarts else {
            needsRebuild = true
            pictureInPictureController.stopPictureInPicture()
            return
        }
        onLog?(CWL("系统画中画已开启"))
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        guard controller === pictureInPictureController else { return }
        if stopPending {
            finishStop()
            return
        }
        clearStartState()
        needsRebuild = true
        guard acceptsStarts else { return }
        onLog?(CWL("系统画中画启动失败：{1}", [String(describing: error.localizedDescription)]))
        onFailure?()
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        onLog?(CWL("系统画中画即将关闭：活动={1}，图层就绪={2}，App={3}，启动中={4}", [String(describing: pictureInPictureController.isPictureInPictureActive), String(describing: surface.isReadyForPictureInPicture), String(describing: UIApplication.shared.applicationState.rawValue), String(describing: isStarting)]))
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard controller === pictureInPictureController else { return }
        let wasOurStop = stopPending
        finishStop()
        guard !wasOurStop else { return }
        onLog?(CWL("系统画中画已关闭"))
        onStopped?()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        guard controller === pictureInPictureController else {
            completionHandler(false)
            return
        }
        if isActive {
            restoreAfterStop = true
        } else {
            onRestore?()
        }
        completionHandler(true)
    }
}

extension CarPlayPictureInPicture: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    setPlaying playing: Bool) {
        // CarPlay is a live stream and cannot be paused independently.
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        // CarPlay is a live stream. Do not return .invalid here: AVKit queries this while the PiP
        // window is opening, and the inline layer briefly reports "not ready" as PiP takes it over.
        // Returning .invalid in that window makes AVKit open and immediately close the PiP window.
        return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
