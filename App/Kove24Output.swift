import CoreImage
import Foundation
import VideoToolbox

/// CarPlay H.264 -> bounded decoder -> safe-area compositor -> 600x1024 H.264 -> ThinkerRide.
final class KoveOutput {
    private let queue = DispatchQueue(label: "CarWithin.kove.output", qos: .userInitiated)
    private var session: Session?

    deinit { stop() }

    func start(localAddress: String, profile: Kove800XProfile,
               onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
               onControl: @escaping (CarPlayControl) -> Void, requestKeyframe: @escaping () -> Void) {
        stop()
        let next = Session(queue: queue, localAddress: localAddress, profile: profile,
                           onState: onState, onLog: onLog, onControl: onControl, requestKeyframe: requestKeyframe)
        session = next
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let profile: Kove800XProfile
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void
        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var skipping = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?
        private let connection: KoveConnection
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        private var lastCodecFailure = -Double.infinity
        private var status = ""

        init(queue: DispatchQueue, localAddress: String, profile: Kove800XProfile,
             onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             onControl: @escaping (CarPlayControl) -> Void, requestKeyframe: @escaping () -> Void) {
            self.queue = queue
            self.profile = profile
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
            self.connection = KoveConnection(localAddress: localAddress, profile: profile,
                onLog: onLog, onControl: onControl)
        }

        func start() {
            report("正在连接凯越 800X 蓝牙与仪表…")
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                connection.start()
                var first = true
                var videoGeneration: UInt64 = 0
                var nextFrame = ProcessInfo.processInfo.systemUptime
                do {
                    while active {
                        try connection.checkHealth()
                        let generation = try connection.waitForVideo()
                        if generation != videoGeneration {
                            videoGeneration = generation
                            first = true
                            nextFrame = ProcessInfo.processInfo.systemUptime
                            report("凯越 800X 已连接，等待 CarPlay 画面…")
                        }
                        let ready = queue.sync { latest != nil }
                        if !ready { Thread.sleep(forTimeInterval: 0.05); continue }
                        let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                        if remaining > 0 { Thread.sleep(forTimeInterval: min(remaining, 0.04)); continue }
                        nextFrame = ProcessInfo.processInfo.systemUptime + 1.0 / Double(profile.fps)
                        let result = queue.sync { () -> H264EncodedFrame? in
                            guard active, let image = latest else { return nil }
                            return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                        }
                        guard let result else {
                            // Keep latency bounded while the first IDR is being produced.
                            first = true
                            requestKeyframe()
                            Thread.sleep(forTimeInterval: 0.05)
                            continue
                        }
                        do {
                            try connection.sendH264(result.data)
                        } catch let error as TailingError {
                            // A dropped or slow channel must not kill the session: wait for the
                            // instrument to reconnect and resume from a fresh IDR.
                            if case .closed = error { first = true; continue }
                            if case .timeout = error {
                                first = true
                                requestKeyframe()
                                Thread.sleep(forTimeInterval: 0.05)
                                continue
                            }
                            throw error
                        }
                        first = false
                        report("正在投屏 · \(profile.title) · H.264 · 安全区 \(profile.topPadding)/\(profile.bottomPadding)")
                    }
                } catch {
                    if active {
                        onLog("凯越 800X 输出失败：\(error.localizedDescription)")
                        report("凯越 800X 连接失败：\(error.localizedDescription)")
                    }
                }
                connection.stop()
                queue.async { [self] in close() }
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        func cancel() {
            lock.withLock { cancelled = true }
            connection.stop()
        }

        func append(_ data: Data, keyframe: Bool) {
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
                if queued >= 6 {
                    let request = !skipping
                    skipping = true
                    return (false, request)
                }
                guard !skipping || keyframe else { return (false, false) }
                skipping = false
                queued += 1
                return (true, false)
            }
            if needsKeyframe { requestKeyframe() }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                decode(data, keyframe: keyframe)
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            do {
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit) { waitingForIDR = true }
                    } else { picture.append(unit) }
                }
                if waitingForIDR {
                    guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                    guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                        requestKeyframe()
                        return
                    }
                    decoder?.invalidate()
                    decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                        output: { [weak self] image in
                            guard let self else { return }
                            self.lock.withLock { self.decoded = image }
                        }, failure: { [weak self] error in
                            guard let self else { return }
                            self.lock.withLock { self.decodeError = error }
                        })
                    waitingForIDR = false
                }
                guard let decoder, !picture.isEmpty else { return }
                try decoder.decode(AnnexB.lengthPrefixed(picture),
                    presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                decoder.waitForFrames()
                let (image, error) = lock.withLock {
                    defer { decoded = nil; decodeError = nil }
                    return (decoded, decodeError)
                }
                if let error { throw error }
                if let image { latest = image }
            } catch {
                decoder?.invalidate()
                decoder = nil
                lock.withLock { decoded = nil; decodeError = nil }
                waitingForIDR = true
                logCodecFailure("解码", error)
                requestKeyframe()
            }
        }

        private func encode(_ image: CVPixelBuffer, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            do {
                if encoder == nil {
                    guard now - lastCodecFailure >= 0.5 else { return nil }
                    encoder = try H264Encoder(width: profile.width, height: profile.height,
                        fps: profile.fps, bitrate: profile.bitrate,
                        profileLevel: kVTProfileLevel_H264_High_4_1) { [weak self] result in
                        guard let self else { return }
                        self.lock.withLock { self.encoded = result }
                    }
                }
                guard let encoder else { return nil }
                let stamp = CMTime(seconds: now, preferredTimescale: 1_000_000)
                try encoder.encode(try fittedImage(image), presentationTime: stamp, forceKeyframe: forceKeyframe)
                encoder.complete()
                let result = lock.withLock {
                    defer { encoded = nil }
                    return encoded
                }
                return try result?.get()
            } catch H264EncoderError.frameDropped {
                return nil
            } catch {
                encoder?.invalidate()
                encoder = nil
                lock.withLock { encoded = nil }
                logCodecFailure("编码", error)
                return nil
            }
        }

        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            let width = profile.width, height = profile.height
            if profile.topPadding == 0, profile.bottomPadding == 0,
               CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                throw ConfigurationError("凯越 800X 画面缓冲区创建失败（\(status)）")
            }
            let source = CIImage(cvPixelBuffer: image)
            let layout = profile.contentLayout(sourceWidth: CVPixelBufferGetWidth(image), sourceHeight: CVPixelBufferGetHeight(image))
            let scaled = source.transformed(by: CGAffineTransform(scaleX: CGFloat(layout.scale), y: CGFloat(layout.scale)))
            let positioned = scaled.transformed(by: CGAffineTransform(translationX: CGFloat(layout.x), y: CGFloat(layout.y)))
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            compositor.render(positioned.composited(over: CIImage(color: .black)).cropped(to: bounds),
                              to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 { onLog("凯越 800X \(stage)恢复：\(error.localizedDescription)") }
            lastCodecFailure = now
        }

        private func report(_ message: String) {
            guard active, message != status else { return }
            status = message
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        func close() {
            lock.withLock { acceptingFrames = false }
            connection.stop()
            decoder?.invalidate(); decoder = nil
            encoder?.invalidate(); encoder = nil
            latest = nil
        }
    }
}
