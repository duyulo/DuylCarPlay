// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import AVFoundation
import CryptoKit
import Darwin
import Network

private final class AudioDatagramPort {
    let port: UInt16
    private var source: DispatchSourceRead?
    var onPacket: ((Data) -> Void)?
    init(queue: DispatchQueue, peerAddress: String) throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var receiveBuffer: Int32 = 512 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, socklen_t(MemoryLayout<Int32>.size))
        var allowed = in_addr()
        guard inet_pton(AF_INET, peerAddress, &allowed) == 1 else { close(fd); throw ProtocolError.malformed(CWL("音频对端地址")) }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); throw POSIXError(.EIO) }
        var count = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &count) } }
        guard named == 0 else { close(fd); throw POSIXError(.EIO) }
        port = UInt16(bigEndian: address.sin_port)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue); self.source = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            // Bound the work per dispatch so media cannot starve control traffic.
            var bytes = [UInt8](repeating: 0, count: 65536)
            for _ in 0..<32 {
                var peer = sockaddr_in(); var size = socklen_t(MemoryLayout<sockaddr_in>.size)
                let length = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &bytes, 65536, 0, $0, &size) } }
                guard length > 0 else { break }
                guard peer.sin_addr.s_addr == allowed.s_addr else { continue }
                self.onPacket?(Data(bytes.prefix(length)))
            }
        }
        source.setCancelHandler { close(fd) }; source.resume()
    }
    func stop() { source?.cancel(); source = nil; onPacket = nil }
    deinit { stop() }
}

final class CarPlayAudio {
    let dataPort: UInt16
    let controlPort: UInt16
    let format: ReceiverAudioFormat
    let connectionID: UInt64
    private let queue: DispatchQueue
    private let data: AudioDatagramPort
    private let control: AudioDatagramPort
    private let cipher: AudioStream
    // Construct the playback graph only when authenticated audio actually arrives. Creating
    // it during RTSP SETUP can block for seconds while iOS switches the CarPlay audio route.
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private let output: AVAudioFormat
    private let decoder: NativeAudioDecoder
    private var microphone: NativeMicrophone?
    private var queuedFrames = 0
    private var active = true
    private var playing = false
    private var rejected = 0
    private var firstTimestamp: UInt32?
    private var lastTimestamp: UInt32?
    private var buffering = true
    private var packets = 0
    private var latePackets = 0
    private var overflowPackets = 0
    private var underruns = 0
    private var nextStatistics = 0.0
    private var retryPlaybackAt = 0.0
    private let feedbackLock = NSLock()
    private var renderedSampleTime: UInt32?
    private var browserClock: (rtp: UInt32, host: UInt64)?
    private static let renderQueue = DispatchQueue(label: "TDSCarKit.audio", qos: .userInteractive)
    // Audio decoding never blocks the video/RTSP queue. All streams share this queue.
    private static var playingStreams = 0
    #if os(iOS)
    private static var hasSpeakerOverride = false
    #endif
    var onLog: ((String) -> Void)?
    /// 1.8.9: decoded PCM tap for wired CarLife audio. Receives
    /// s16le 48 kHz stereo chunks (~20 ms) and whether this stream is
    /// prompt/alert (CarLife TTS ch4) vs music (ch3).
    var onPCM: ((Data, Bool) -> Void)?
    /// 1.9.0: phone-microphone state for UI (capturing, detail).
    var onMicrophoneState: ((Bool, String) -> Void)?
    private var microphoneStarted = false
    /// Start phone-mic capture as soon as the iPhone requests the
    /// voice uplink (SETUP), independent of downlink playback.
    /// Previously capture only started inside the local-playback
    /// branch, which wired audio (1.8.9) returns before reaching,
    /// so the microphone never started in wired/auto mode.
    func beginMicrophone() {
        guard let microphone, !microphoneStarted else { return }
        microphoneStarted = true
        microphone.onLog = onLog
        microphone.onState = { [weak self] capturing, detail in
            self?.onMicrophoneState?(capturing, detail)
        }
        microphone.start() // 1.9.7: serialized on its uplink queue
    }
    let audioType: String
    private var pcmAccumulator = Data()
    private var wiredLogged = false
    /// Wired route (MyLife 有线 / 自动+CarLife 输出): forward PCM to
    /// the head unit and do not play locally (no Bluetooth needed,
    /// no speaker echo). Bluetooth/speaker routes keep local playback.
    private var wiredAudio: Bool {
        let route = UserDefaults.standard.object(forKey: "duylAudioRoute") as? Int ?? 0
        return route == 3 || route == 0
    }
    init(secret: SymmetricKey, peerAddress: String, connectionID: UInt64, format: ReceiverAudioFormat, microphonePort: UInt16? = nil, audioType: String = "") throws {
        self.audioType = audioType
        self.queue = Self.renderQueue; self.connectionID = connectionID; self.format = format
        decoder = try NativeAudioDecoder(format: format)
        output = decoder.output
        cipher = AudioStream(secret: secret, connectionID: connectionID)
        data = try AudioDatagramPort(queue: Self.renderQueue, peerAddress: peerAddress)
        control = try AudioDatagramPort(queue: Self.renderQueue, peerAddress: peerAddress)
        dataPort = data.port; controlPort = control.port
        if let microphonePort, !format.isAAC, format.channels == 1 {
            microphone = NativeMicrophone(secret: secret, connectionID: connectionID, address: peerAddress, port: microphonePort, format: format)
        }
        data.onPacket = { [weak self] in self?.receive($0) }
    }
    private func receive(_ wire: Data) {
        guard active else { return }
        do {
            let packet = try cipher.receive(wire)
            // Decode every accepted compressed packet to preserve the codec's overlap state.
            packets += 1
            if let lastTimestamp, Int32(bitPattern: packet.timestamp &- lastTimestamp) <= 0 { latePackets += 1; return }
            lastTimestamp = packet.timestamp
            guard let buffer = try decoder.decode(packet.samples) else { return }
            if wiredAudio, onPCM != nil {
                // 1.8.9: forward decoded PCM to CarLife, skip local
                // playback entirely (head unit is the speaker now).
                if !wiredLogged {
                    wiredLogged = true
                    onLog?(CWL("有线音频：CarPlay 音频流 {1} 转发车机（{2} Hz/{3} 声道→48k/16bit/立体声），本机不播放",
                               [audioType.isEmpty ? CWL("media") : audioType,
                                String(describing: format.sampleRate), String(describing: format.channels)]))
                }
                forwardPCM(buffer)
                return
            }
            let frames = Int(buffer.frameLength)
            guard queuedFrames + frames <= format.sampleRate * 2 else { overflowPackets += 1; return }
            if !playing {
                let now = ProcessInfo.processInfo.systemUptime
                guard now >= retryPlaybackAt else { return }
                retryPlaybackAt = now + 0.5
                #if os(iOS)
                let session = AVAudioSession.sharedInstance()
                // DuylCarPlay 声音出口：0 自动 / 1 车机蓝牙 / 2 iPhone 扬声器 / 3 MyLife（有线，PCM 转发车机）；自动+CarLife 输出同样走有线
                let audioRoute = UserDefaults.standard.object(forKey: "duylAudioRoute") as? Int ?? 0
                let needsDuplexCategory = microphone != nil || Self.hasSpeakerOverride || audioRoute == 2
                var options: AVAudioSession.CategoryOptions = (Self.hasSpeakerOverride || audioRoute == 2) ? [.defaultToSpeaker] : []
                if audioRoute != 2 { options.insert(.allowBluetoothA2DP) }
                // 1.9.6: never interrupt the app that asked for
                // speech (WeChat voice occupied) — mix always when
                // a microphone uplink exists or keep-alive holds.
                if BackgroundKeepAlive.holdsAudioSession || microphone != nil { options.insert(.mixWithOthers) }
                let category: AVAudioSession.Category = needsDuplexCategory ? .playAndRecord : .playback
                if session.category != category || session.mode != .default || session.categoryOptions != options {
                    try session.setCategory(category, mode: .default, options: options)
                }
                markStep("激活音频会话（\(label)）")
        try session.setActive(true)
                if audioRoute == 2 {
                    if session.category != .playAndRecord {
                        try session.setCategory(.playAndRecord, mode: .default, options: options.union(.defaultToSpeaker))
                    }
                    try session.overrideOutputAudioPort(.speaker)
                    Self.hasSpeakerOverride = true
                    onLog?(CWL("声音出口：iPhone 扬声器"))
                } else if audioRoute == 1 {
                    try? session.overrideOutputAudioPort(.none)
                    Self.hasSpeakerOverride = false
                    onLog?(CWL("声音出口：车机蓝牙（需已配对并选中车机蓝牙）"))
                } else if session.currentRoute.outputs.contains(where: { $0.portType == .carAudio })
                    && !session.currentRoute.outputs.contains(where: { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP }) {
                    // In the same-device session CarAudio is our own virtual CarPlay receiver.
                    // Feeding decoded audio back into that route leaves the physical speaker silent.
                    if session.category != .playAndRecord {
                        try session.setCategory(.playAndRecord, mode: .default, options: options.union(.defaultToSpeaker))
                    }
                    do {
                        try session.overrideOutputAudioPort(.speaker)
                        Self.hasSpeakerOverride = true
                        onLog?(CWL("本机音频避开 CarPlay 路由，改用 iPhone 扬声器"))
                    } catch {
                        Self.deactivateSessionIfIdle()
                        throw error
                    }
                }
                #endif
                let engine: AVAudioEngine
                if let existing = self.engine { engine = existing }
                else {
                    engine = AVAudioEngine()
                    let player = AVAudioPlayerNode()
                    engine.attach(player); engine.connect(player, to: engine.mainMixerNode, format: output)
                    self.engine = engine; self.player = player
                }
                do { try engine.start() } catch {
                    #if os(iOS)
                    Self.deactivateSessionIfIdle()
                    #endif
                    throw error
                }
                playing = true; Self.playingStreams += 1
                beginMicrophone()
                firstTimestamp = packet.timestamp
                onLog?(CWL("原生 {1} 播放已开始：{2} Hz，{3} 声道", [String(describing: format.name), String(describing: format.sampleRate), String(describing: format.channels)]))
                #if os(iOS)
                onLog?(CWL("音频输出路由：{1}", [String(describing: AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ", "))]))
                #endif
            }
            guard let player else { return }
            queuedFrames += frames
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self, self.active else { return }
                    self.queuedFrames = max(0, self.queuedFrames - frames)
                    if self.queuedFrames == 0, !self.buffering {
                        self.player?.pause(); self.buffering = true; self.underruns += 1
                    }
                }
            }
            let prebuffer = format.sampleRate * (format.isAAC ? 180 : 40) / 1000
            if buffering, queuedFrames >= prebuffer {
                player.play(); buffering = false
            }
            updateFeedback()
            let now = ProcessInfo.processInfo.systemUptime
            if now >= nextStatistics {
                nextStatistics = now + 5
                onLog?(CWL("音频状态：数据包={1}，队列={2}ms，欠载={3}，延迟={4}，溢出={5}，拒绝={6}", [String(describing: packets), String(describing: queuedFrames * 1000 / format.sampleRate), String(describing: underruns), String(describing: latePackets), String(describing: overflowPackets), String(describing: rejected)]))
            }

        } catch {
            rejected += 1
            if rejected <= 3 { onLog?(CWL("音频数据包被拒绝：{1}", [String(describing: error.localizedDescription)])) }
        }
    }

    /// Convert decoded Float32 PCM to s16le 48 kHz stereo, chunked
    /// to ~20 ms (960 frames). Linear resample when the CarPlay
    /// stream is not already 48 kHz; mono is duplicated.
    private func forwardPCM(_ buffer: AVAudioPCMBuffer) {
        guard let planes = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let inFrames = Int(buffer.frameLength)
        let inRate = format.sampleRate
        let outFrames = max(1, inFrames * 48000 / max(1, inRate))
        var chunk = Data(capacity: outFrames * 4)
        for frame in 0..<outFrames {
            let src = min(inFrames - 1, frame * inRate / 48000)
            for channel in 0..<2 {
                let plane = planes[min(channel, format.channels - 1)]
                let value = plane[src].isFinite ? max(-1, min(1, plane[src])) : 0
                let sample = UInt16(bitPattern: Int16(value * 32767))
                chunk.append(UInt8(truncatingIfNeeded: sample))
                chunk.append(UInt8(truncatingIfNeeded: sample >> 8))
            }
        }
        pcmAccumulator.append(chunk)
        let prompt = ["alert", "navigation", "prompt"].contains(audioType)
        while pcmAccumulator.count >= 3840 {
            let piece = Data(pcmAccumulator.prefix(3840))
            pcmAccumulator.removeFirst(3840)
            onPCM?(piece, prompt)
        }
    }

    private func updateFeedback() {
        guard let firstTimestamp, let player, let render = player.lastRenderTime,
              let position = player.playerTime(forNodeTime: render) else { return }
        let rendered = firstTimestamp &+ UInt32(truncatingIfNeeded: max(0, position.sampleTime))
        feedbackLock.lock()
        renderedSampleTime = rendered
        feedbackLock.unlock()
    }

    func feedback(type: Int, ntp: UInt64) -> [String: Any] {
        // Never wait for AVAudioEngine or an iOS route transition on the RTSP/video queue.
        feedbackLock.lock()
        let rendered = renderedSampleTime
        feedbackLock.unlock()
        var info: [String: Any] = ["type": type, "sampleRate": format.sampleRate]
        if let rendered {
            info["sampleTime"] = NSNumber(value: rendered)
            info["timestamp"] = NSNumber(value: ntp)
            info["streamConnectionID"] = NSNumber(value: connectionID)
        }
        return info
    }

    func stop() {
        // Keep this stream alive until its queued teardown completes; a replacement stream may
        // negotiate immediately, but the render queue always observes the old stop first.
        queue.async { self.stopOnQueue() }
    }
    static func endMediaSession() {
        #if os(iOS)
        renderQueue.async { deactivateSessionIfIdle(releaseSpeakerOverride: true) }
        #endif
    }
    private func stopOnQueue() {
        guard active else { return }; active = false
        microphone?.stop(); microphone = nil // 1.9.7: stop is queue-serialized
        data.stop(); control.stop(); player?.stop(); engine?.stop(); queuedFrames = 0
        if playing {
            playing = false; Self.playingStreams -= 1
            #if os(iOS)
            Self.deactivateSessionIfIdle()
            #endif
        }
    }
    #if os(iOS)
    /// Releases the shared session after the last stream, unless the background keep-alive still
    /// plays in it: deactivating would stop that player too and iOS would suspend the app.
    private static func deactivateSessionIfIdle(releaseSpeakerOverride: Bool = false) {
        guard playingStreams == 0 else { return }
        let session = AVAudioSession.sharedInstance()
        let keepAlive = BackgroundKeepAlive.holdsAudioSession
        if hasSpeakerOverride {
            // A CarPlay audio format change tears down the old RTP stream. Keep the
            // output route through that replacement so iOS does not renegotiate again.
            guard releaseSpeakerOverride else { return }
            hasSpeakerOverride = false
            try? session.overrideOutputAudioPort(.none)
            try? session.setCategory(.playback, mode: .default, options: keepAlive ? [.mixWithOthers] : [])
        }
        guard !keepAlive else { return }
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }
    #endif
}

/// Converts one authenticated RTP payload to native Float32 PCM.
/// AAC payloads are raw access units, not ADTS containers.
final class NativeAudioDecoder {
    let output: AVAudioFormat
    private let format: ReceiverAudioFormat
    private var converter: AVAudioConverter?
    private var compressed: AVAudioFormat?
    init(format: ReceiverAudioFormat) throws {
        self.format = format
        output = AVAudioFormat(standardFormatWithSampleRate: Double(format.sampleRate), channels: AVAudioChannelCount(format.channels))!
        if format.isAAC || format.isOpus {
            var description = AudioStreamBasicDescription(mSampleRate: Double(format.sampleRate), mFormatID: format.isOpus ? kAudioFormatOpus : kAudioFormatMPEG4AAC,
                mFormatFlags: format.isOpus ? 0 : 2, mBytesPerPacket: 0, mFramesPerPacket: format.isOpus ? UInt32(format.sampleRate / 50) : 1024, mBytesPerFrame: 0,
                mChannelsPerFrame: UInt32(format.channels), mBitsPerChannel: 0, mReserved: 0)
            guard let input = AVAudioFormat(streamDescription: &description), let codec = AVAudioConverter(from: input, to: output) else {
                throw ProtocolError.malformed(CWL("{1} 解码器不可用", [String(describing: format.name)]))
            }
            if format.isAAC { codec.magicCookie = Data(format.sampleRate == 44100 ? [0x12, 0x10] : [0x11, 0x90]) }
            codec.primeMethod = .none
            compressed = input; converter = codec
        }
    }
    func decode(_ payload: Data) throws -> AVAudioPCMBuffer? {
        guard !payload.isEmpty, payload.count <= 65507 else { throw ProtocolError.malformed(CWL("音频载荷大小")) }
        if let converter, let compressed {
            let input = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: payload.count)
            input.packetCount = 1; input.byteLength = UInt32(payload.count)
            payload.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: payload.count) }
            input.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: format.isOpus ? 0 : 1024, mDataByteSize: UInt32(payload.count))
            guard let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: format.isOpus ? AVAudioFrameCount(format.sampleRate * 120 / 1000) : 1024) else { throw ProtocolError.malformed(CWL("AAC 输出缓冲区")) }
            var supplied = false, error: NSError?
            let status = converter.convert(to: pcm, error: &error) { _, state in
                if supplied { state.pointee = .noDataNow; return nil }
                supplied = true; state.pointee = .haveData; return input
            }
            if status == .error { throw error ?? NSError(domain: "TDSAudio", code: 1) }
            return pcm.frameLength > 0 ? pcm : nil
        }
        let frameBytes = format.channels * 2
        guard payload.count % frameBytes == 0 else { throw ProtocolError.malformed(CWL("PCM 帧大小")) }
        let frames = payload.count / frameBytes
        guard frames <= format.sampleRate / 4,
              let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(frames)), let planes = buffer.floatChannelData else {
            throw ProtocolError.malformed(CWL("PCM 输出缓冲区"))
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        payload.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for frame in 0..<frames {
                for channel in 0..<format.channels {
                    let index = (frame * format.channels + channel) * 2
                    let sample = Int16(bitPattern: UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1]))
                    planes[channel][frame] = Float(sample) / 32768
                }
            }
        }
        return buffer
    }
}

/// On-demand mono PCM/Opus capture for a negotiated voice uplink. All state is main-thread.
/// Music streams never request microphone permission or activate recording.
private final class NativeMicrophone {
    private var engine = AVAudioEngine()
    private let packetizer: MicrophonePacketizer
    private let connection: NWConnection
    private let rate: Int
    private let format: ReceiverAudioFormat
    private var opusEncoder: NativeOpusEncoder?
    private let slots = DispatchSemaphore(value: 4)
    private var converter: AVAudioConverter?
    // 1.9.7: explicit state machine, all mutations on uplinkQueue.
    // Real-car crash 2026-12-16: second voice SETUP killed the
    // process during capture start (log tail lost, async append);
    // capture start ran synchronously on the main thread with no
    // re-entry guard across instances and no step markers.
    private enum State { case idle, starting, capturing, stopped }
    private var state: State = .idle
    private var generation = 0
    private let uplinkQueue = DispatchQueue(label: "TDSCarKit.microphone", qos: .userInteractive)
    private var installedTap = false
    private var pending = Data()
    private var failures = 0
    private var sentPackets = 0
    private var connectionStarted = false
    private var configurationObserver: NSObjectProtocol?
    private var converterFailures = 0
    // 1.9.1: the iPhone re-SETUPs the uplink every ~200 ms while
    // capture keeps failing; without a shared backoff each retry
    // re-runs the full session/engine setup and floods the log.
    private static var lastFailureAt = 0.0
    private static var consecutiveFailures = 0
    private static var lastBackoffLogAt = 0.0
    private static var permissionLogged = false
    // 1.9.6: the iPhone tears the uplink down ~0-200 ms after
    // SETUP and re-SETUPs in a loop (real-car log 2026-12-16:
    // every cycle fed 0 packets). Silence keepalive from SETUP,
    // log rate limiting, and a delayed session restore below
    // attack the loop and its churn; the process also died
    // mid-loop twice with no stop reason (watchdog/jetsam
    // suspect), so per-cycle work must stay cheap.
    private var silenceTimer: DispatchSourceTimer?
    private var silencePayload: Data?
    private var silencePackets = 0
    private var lastRealPacketAt = 0.0
    private static var lastCycleLogAt = 0.0
    private static var pendingSessionRestore: DispatchWorkItem?
    private static var activeCaptures = 0
    private static let activeCapturesLock = NSLock()
    private static func changeActiveCaptures(_ delta: Int) {
        activeCapturesLock.lock(); activeCaptures = max(0, activeCaptures + delta); activeCapturesLock.unlock()
    }
    private static var hasActiveCapture: Bool {
        activeCapturesLock.lock(); defer { activeCapturesLock.unlock() }; return activeCaptures > 0
    }
    /// Synchronous step marker: if the process dies mid-start the
    /// next launch reports the exact step (log append is async
    /// and its tail is lost on crash).
    private func markStep(_ step: String) {
        let defaults = UserDefaults.standard
        defaults.set(step, forKey: "duylMicStep")
        defaults.synchronize()
        onLog?("麦克风启动步骤：\(step)")
    }
    private static func cycleLogDue() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastCycleLogAt >= 2 else { return false }
        lastCycleLogAt = now
        return true
    }
    var onLog: ((String) -> Void)?
    var onState: ((Bool, String) -> Void)?
    init(secret: SymmetricKey, connectionID: UInt64, address: String, port: UInt16, format: ReceiverAudioFormat) {
        self.rate = format.sampleRate; self.format = format
        packetizer = MicrophonePacketizer(secret: secret, connectionID: connectionID)
        connection = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port(rawValue: 9)!, using: .udp)
    }
    func start() { uplinkQueue.async { self.startOnQueue() } }
    private func startOnQueue() {
        guard state == .idle else {
            onLog?("麦克风启动忽略：状态非 idle（防重入）")
            return
        }
        state = .starting
        generation += 1
        let gen = generation
        markStep("SETUP 启动")
        // 1.9.6: uplink socket + silence keepalive start at SETUP,
        // before permission/capture: the phone tore the stream
        // down before the first real packet could ever be sent.
        if !connectionStarted { connection.start(queue: uplinkQueue); connectionStarted = true }
        startSilenceKeepalive()
        #if os(iOS)
        markStep("请求麦克风权限")
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            guard let self else { return }
            self.uplinkQueue.async {
                guard self.state == .starting, self.generation == gen else { return }
                if granted {
                    if !Self.permissionLogged { Self.permissionLogged = true; self.onLog?(CWL("手机麦克风权限已授权")) }
                    self.beginCapture()
                }
                else {
                    self.onLog?(CWL("麦克风权限被拒绝，语音输入不可用（系统设置→DuylCarPlay→麦克风可重新开启）"))
                    DispatchQueue.main.async { self.onState?(false, CWL("权限被拒绝")) }
                    self.stopOnQueue()
                }
            }
        }
        #else
        onLog?(CWL("麦克风采集需要使用 iPhone/iPad 目标"))
        #endif
    }
    /// 20 ms silent frames until real capture packets flow (and
    /// whenever capture stalls >40 ms), so the phone always sees
    /// a live uplink from SETUP onward. Runs on uplinkQueue,
    /// serial with send(): encoder/packetizer/socket never race.
    private func startSilenceKeepalive() {
        guard silenceTimer == nil else { return }
        if format.isOpus, opusEncoder == nil { opusEncoder = try? NativeOpusEncoder(rate: rate) }
        let timer = DispatchSource.makeTimerSource(queue: uplinkQueue)
        timer.schedule(deadline: .now() + 0.02, repeating: 0.02)
        timer.setEventHandler { [weak self] in
            guard let self, self.state == .starting || self.state == .capturing else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - self.lastRealPacketAt >= 0.04 else { return }
            if self.silencePayload == nil {
                let silencePCM = Data(count: self.rate / 50 * 2)
                if self.format.isOpus {
                    // Never send raw PCM on an Opus stream; retry
                    // next tick while the encoder primes.
                    guard let encoder = self.opusEncoder,
                          let encoded = try? encoder.encode(silencePCM) else { return }
                    self.silencePayload = encoded
                } else {
                    self.silencePayload = silencePCM
                }
            }
            guard let payload = self.silencePayload,
                  let wire = try? self.packetizer.seal(payload, frames: UInt32(self.rate / 50)) else { return }
            self.silencePackets += 1
            if self.silencePackets == 1 {
                self.onLog?("手机麦克风静音保活已开始（采集就绪前先喂静音包，防 iPhone 立即拆流）")
            }
            self.connection.send(content: wire, completion: .contentProcessed { _ in })
        }
        timer.resume()
        silenceTimer = timer
    }
    private static func describe(_ format: AVAudioFormat) -> String {
        "\(Int(format.sampleRate))Hz \(format.channelCount)ch common=\(format.commonFormat.rawValue) interleaved=\(format.isInterleaved)"
    }
    private func recordFailure() {
        Self.lastFailureAt = ProcessInfo.processInfo.systemUptime
        Self.consecutiveFailures += 1
    }
    private func beginCapture() {
        guard state == .starting else { return } // on uplinkQueue
        Self.pendingSessionRestore?.cancel(); Self.pendingSessionRestore = nil
        // Backoff: a failing uplink is re-requested every ~200 ms;
        // do not re-run full setup (or flood the log) each time.
        // The next SETUP after the window retries for real.
        let now = ProcessInfo.processInfo.systemUptime
        let backoff = min(2.0, 0.25 * pow(2.0, Double(min(Self.consecutiveFailures, 3))))
        if Self.lastFailureAt > 0, now - Self.lastFailureAt < backoff {
            if now - Self.lastBackoffLogAt >= 2 {
                Self.lastBackoffLogAt = now
                onLog?("手机麦克风启动退避中（连续失败 \(Self.consecutiveFailures) 次，\(String(format: "%.1f", backoff)) 秒内不重复启动）")
            }
            DispatchQueue.main.async { self.onState?(false, CWL("启动失败")) }
            stopOnQueue()
            return
        }
        if format.isOpus, opusEncoder == nil {
            do { opusEncoder = try NativeOpusEncoder(rate: rate) } catch {
                recordFailure()
                onLog?("无法启动麦克风：Opus 编码器构造失败（\(rate) Hz，帧长 \(rate / 50)）：\(error.localizedDescription)")
                DispatchQueue.main.async { self.onState?(false, CWL("启动失败")) }
                stopOnQueue()
                return
            }
        }
        // 1.9.1 fallback ladder. 1.9.0 real-car log: first attempt
        // died in the format guard ("麦克风格式": input format
        // invalid / converter nil right after enabling voice
        // processing), later attempts died in engine.start with
        // avfaudio 'fmt?' (2003329396) because the tap was
        // installed with the queried input format, which voice
        // processing had already changed. Fixes: tap format nil
        // (hardware format), converter built lazily from the
        // first buffer's actual format, fresh engine per attempt,
        // and degrade voiceChat+VP -> voiceChat -> default.
        // 1.9.7: plain capture first; voice processing (echo
        // cancellation) is the top crash suspect on the second
        // start and is demoted to last resort.
        let attempts: [(label: String, voiceChat: Bool, voiceProcessing: Bool)] = [
            ("voiceChat普通采集", true, false),
            ("default普通采集", false, false),
            ("voiceChat+回声消除", true, true),
        ]
        var lastError: Error?
        for attempt in attempts {
            do {
                try startCaptureAttempt(label: attempt.label, voiceChat: attempt.voiceChat, voiceProcessing: attempt.voiceProcessing)
                Self.consecutiveFailures = 0
                state = .capturing
                Self.changeActiveCaptures(1)
                markStep("采集中（\(attempt.label)）")
                if Self.cycleLogDue() {
                    onLog?(CWL("手机麦克风采集中：{1} {2} Hz 单声道，20ms/包喂回 CarPlay 会话", [String(describing: format.name), String(describing: rate)]))
                }
                let detail = CWL("{1} {2} Hz", [String(describing: format.name), String(describing: rate)])
                DispatchQueue.main.async { self.onState?(true, detail) }
                return
            } catch {
                lastError = error
                onLog?("麦克风启动档位「\(attempt.label)」失败：\(error.localizedDescription)，降级重试")
                teardownEngine()
            }
        }
        recordFailure()
        onLog?(CWL("无法启动麦克风：{1}", [String(describing: lastError?.localizedDescription ?? "未知错误")]))
        DispatchQueue.main.async { self.onState?(false, CWL("启动失败")) }
        stopOnQueue()
    }
    private func startCaptureAttempt(label: String, voiceChat: Bool, voiceProcessing: Bool) throws {
        teardownEngine()
        engine = AVAudioEngine()
        #if os(iOS)
        // Capture must configure the session itself: wired audio
        // never activates local playback, so nothing else sets
        // playAndRecord.
        let session = AVAudioSession.sharedInstance()
        let route = UserDefaults.standard.object(forKey: "duylAudioRoute") as? Int ?? 0
        // 1.9.6: mixWithOthers always. Without it our
        // playAndRecord activation interrupts the very app that
        // asked for speech (WeChat: 「语音被其他应用占用」) and
        // iOS then tears the uplink down and re-SETUPs in a loop.
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP, .mixWithOthers]
        if route == 2 { options.insert(.defaultToSpeaker) }
        markStep("设置会话类别（\(label)）")
        try session.setCategory(.playAndRecord, mode: voiceChat ? .voiceChat : .default, options: options)
        try? session.setPreferredSampleRate(Double(rate))
        try? session.setPreferredIOBufferDuration(0.02)
        // Capture the phone's own microphone, not the virtual
        // CarAudio accessory input (real-car log: 输入路由=
        // CarAudio, i.e. ourselves — a loop with no real mic).
        let available = session.availableInputs ?? []
        if let builtIn = available.first(where: { $0.portType == .builtInMic }) {
            try? session.setPreferredInput(builtIn)
        }
        try session.setActive(true)
        if Self.cycleLogDue() {
            onLog?("麦克风会话：档位 \(label)，session 采样率 \(Int(session.sampleRate)) Hz，输入可用=\(session.isInputAvailable)，输入路由=\(session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ","))，可用输入=\(available.map { $0.portType.rawValue }.joined(separator: ","))")
        }
        if voiceProcessing, #available(iOS 13.0, *) {
            markStep("开启回声消除（\(label)）")
            do { try engine.inputNode.setVoiceProcessingEnabled(true) }
            catch { onLog?(CWL("麦克风回声消除不可用，普通采集：{1}", [String(describing: error.localizedDescription)])) }
        }
        #endif
        markStep("引擎 prepare（\(label)）")
        engine.prepare()
        let input = engine.inputNode.outputFormat(forBus: 0)
        if Self.cycleLogDue() {
            onLog?("麦克风输入格式（档位 \(label)）：\(Self.describe(input))")
        }
        guard input.sampleRate > 0, input.channelCount > 0 else {
            throw ProtocolError.malformed(CWL("麦克风输入格式无效 \(Self.describe(input))"))
        }
        if !connectionStarted { connection.start(queue: uplinkQueue); connectionStarted = true }
        markStep("安装 tap（\(label)）")
        installTap()
        markStep("引擎 start（\(label)）")
        try engine.start()
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.uplinkQueue.async { self.handleConfigurationChange() }
        }
    }
    private func installTap() {
        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
        let slots = self.slots
        // format nil = the input node's actual hardware format.
        // Passing the queried format is what produced 'fmt?' on
        // engine.start after voice processing changed it.
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            guard slots.wait(timeout: .now()) == .success else { return }
            guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { slots.signal(); return }
            copy.frameLength = buffer.frameLength
            let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            for index in 0..<source.count {
                if let src = source[index].mData, let dst = target[index].mData {
                    dst.copyMemory(from: src, byteCount: Int(source[index].mDataByteSize))
                }
            }
            guard let self else { slots.signal(); return }
            self.uplinkQueue.async {
                defer { slots.signal() }
                guard self.state == .capturing else { return }
                self.send(copy)
            }
        }
        installedTap = true
    }
    private func handleConfigurationChange() {
        guard state == .capturing else { return } // on uplinkQueue
        let input = engine.inputNode.outputFormat(forBus: 0)
        onLog?("麦克风音频配置变化，重装 tap：输入格式 \(Self.describe(input))")
        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
        converter = nil
        installTap()
        if !engine.isRunning {
            do { try engine.start() } catch {
                onLog?("麦克风配置变化后重启引擎失败：\(error.localizedDescription)")
            }
        }
    }
    private func teardownEngine() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver); self.configurationObserver = nil }
        engine.stop()
        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
        converter = nil
    }
    private func send(_ input: AVAudioPCMBuffer) {
        // Converter is built from the first buffer's actual format
        // (and rebuilt if it changes), never from a format queried
        // before voice processing / engine start settled.
        if converter == nil
            || converter?.inputFormat.sampleRate != input.format.sampleRate
            || converter?.inputFormat.channelCount != input.format.channelCount
            || converter?.inputFormat.commonFormat != input.format.commonFormat
            || converter?.inputFormat.isInterleaved != input.format.isInterleaved {
            guard let output = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
                  let built = AVAudioConverter(from: input.format, to: output) else {
                converterFailures += 1
                if converterFailures <= 3 {
                    onLog?("麦克风转换器构造失败：源 \(Self.describe(input.format)) → 目标 \(rate)Hz 1ch")
                }
                return
            }
            converter = built
            onLog?("麦克风转换器：源 \(Self.describe(input.format)) → 目标 \(rate)Hz 1ch Float32")
        }
        guard let converter else { return }
        do {
            let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * Double(rate) / input.format.sampleRate)) + 32
            guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return }
            var supplied = false, error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if supplied { state.pointee = .noDataNow; return nil }
                supplied = true; state.pointee = .haveData; return input
            }
            if status == .error { throw error ?? NSError(domain: "TDSMicrophone", code: 1) }
            guard let samples = output.floatChannelData?[0] else { return }
            for index in 0..<Int(output.frameLength) {
                let scaled = samples[index].isFinite ? max(-32768, min(32767, samples[index] * 32768)) : 0
                let sample = UInt16(bitPattern: Int16(scaled))
                pending.append(UInt8(truncatingIfNeeded: sample >> 8)); pending.append(UInt8(truncatingIfNeeded: sample))
            }
            let frames = rate / 50, bytes = frames * 2
            while pending.count >= bytes {
                let pcm = Data(pending.prefix(bytes))
                pending.removeFirst(bytes)
                let payload: Data
                if let opusEncoder {
                    guard let encoded = try opusEncoder.encode(pcm) else { continue }
                    payload = encoded
                } else { payload = pcm }
                let wire = try packetizer.seal(payload, frames: UInt32(frames))
                sentPackets += 1
                lastRealPacketAt = ProcessInfo.processInfo.systemUptime
                if sentPackets == 1 || sentPackets % 250 == 0 {
                    onLog?(CWL("手机麦克风已喂回 {1} 包（{2} Hz {3}）", [String(describing: sentPackets), String(describing: rate), String(describing: format.name)]))
                }
                connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                    if error != nil { self?.stop() }
                })
            }
        } catch {
            failures += 1
            if failures <= 3 { onLog?(CWL("麦克风转换失败：{1}", [String(describing: error.localizedDescription)])) }
        }
    }
    func stop() { uplinkQueue.async { self.stopOnQueue() } }
    private func stopOnQueue() {
        guard state != .stopped else { return }
        let wasCapturing = state == .capturing
        state = .stopped
        generation += 1
        silenceTimer?.cancel(); silenceTimer = nil
        teardownEngine()
        connection.cancel(); pending.removeAll()
        markStep("已停止")
        if wasCapturing {
            Self.changeActiveCaptures(-1)
            if sentPackets > 0 || Self.cycleLogDue() {
                onLog?(CWL("手机麦克风已停止，本轮喂回 {1} 包（静音保活 {2} 包）", [String(describing: sentPackets), String(describing: silencePackets)]))
            }
            DispatchQueue.main.async { self.onState?(false, CWL("已停止")) }
            Self.scheduleSessionRestore(onLog: onLog)
        }
    }
    /// 1.9.6: after the uplink ends, hand the audio session back
    /// (playback+mix for the keep-alive, or deactivate notifying
    /// others) so WeChat etc. can record again. Delayed 1.5 s
    /// and cancelled by the next capture, so the SETUP/TEARDOWN
    /// loop does not flip the category every 200 ms.
    private static func scheduleSessionRestore(onLog: ((String) -> Void)?) {
        pendingSessionRestore?.cancel()
        let work = DispatchWorkItem {
            pendingSessionRestore = nil
            #if os(iOS)
            guard !hasActiveCapture else { return }
            let session = AVAudioSession.sharedInstance()
            guard session.category == .playAndRecord else { return }
            if BackgroundKeepAlive.holdsAudioSession {
                try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try? session.setActive(true)
                onLog?("麦克风会话已降回播放（后台保持继续），不再占用麦克风")
            } else {
                try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                onLog?("麦克风会话已释放并通知其他应用")
            }
            #endif
        }
        pendingSessionRestore = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }
}

/// One 20-ms mono voice packet. Uses Apple's codec, with no Ogg/container header.
final class NativeOpusEncoder {
    private let converter: AVAudioConverter
    private let pcm: AVAudioFormat
    private let compressed: AVAudioFormat
    private let frames: Int
    init(rate: Int) throws {
        frames = rate / 50
        pcm = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        var description = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(frames), mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let format = AVAudioFormat(streamDescription: &description),
              let codec = AVAudioConverter(from: pcm, to: format) else { throw ProtocolError.malformed(CWL("Opus 编码器不可用")) }
        compressed = format; converter = codec
        converter.primeMethod = .none
        converter.bitRate = rate == 48000 ? 64000 : 32000
    }
    func encode(_ bigEndianPCM: Data) throws -> Data? {
        guard bigEndianPCM.count == frames * 2,
              let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(frames)) else {
            throw ProtocolError.malformed(CWL("Opus 麦克风帧大小"))
        }
        input.frameLength = AVAudioFrameCount(frames)
        guard let channel = input.floatChannelData?[0] else {
            throw ProtocolError.malformed(CWL("Opus 麦克风缓冲区"))
        }
        bigEndianPCM.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for index in 0..<frames {
                channel[index] = Float(Int16(bitPattern: UInt16(bytes[index * 2]) << 8 | UInt16(bytes[index * 2 + 1]))) / 32768
            }
        }
        let packet = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: 4096)
        var supplied = false, error: NSError?
        let status = converter.convert(to: packet, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return input
        }
        if status == .error { throw error ?? NSError(domain: "TDSOpus", code: 1) }
        guard packet.packetCount > 0, packet.byteLength > 0 else { return nil }
        return Data(bytes: packet.data, count: Int(packet.byteLength))
    }
}
