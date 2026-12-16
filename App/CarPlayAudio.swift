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
    /// 1.9.9: head-unit mic PCM (CarLife ch5) into the uplink.
    func feedCarMicPCM(_ data: Data, channel: Int, id: Int) {
        microphone?.feedCarPCM(data, channel: channel, id: id)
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

/// 1.9.9: microphone source/factor settings (设置→声音→麦克风).
/// Source: 0 自动 / 1 车机麦克风 / 2 手机麦克风. Factors apply to
/// manual phone capture; auto-test rotation overrides mode/input
/// per combo but honors mix/silence/car-format factors.
struct MicSettings {
    var source: Int
    var autoTest: Bool
    var sessionMode: Int // 0 default / 1 voiceChat / 2 voiceChat+回声消除
    var input: Int // 0 内置麦克风 / 1 系统默认
    var mixWithOthers: Bool
    var silenceKeepalive: Bool
    var carRate: Int // 0 自动(16k) / 16000 / 24000 / 48000
    var carChannels: Int // 0 自动(单) / 1 / 2
    var encoding: Int // 0 按 iPhone 请求 / 1 优先 Opus / 2 优先 PCM（请求决定，见日志）
    var carTrigger: Int // 1.10.2 车机麦触发变体 0 VR运行+MIC车机/1 AEC左/2 全部运行/3 AEC右/4 不触发
    static func load() -> MicSettings {
        let d = UserDefaults.standard
        func int(_ key: String, _ fallback: Int) -> Int { d.object(forKey: key) as? Int ?? fallback }
        func bool(_ key: String, _ fallback: Bool) -> Bool { d.object(forKey: key) as? Bool ?? fallback }
        return MicSettings(source: int("duylMicSource", 0), autoTest: bool("duylMicAutoTest", true),
                           sessionMode: int("duylMicSessionMode", 0), input: int("duylMicInput", 0),
                           mixWithOthers: bool("duylMicMix", true), silenceKeepalive: bool("duylMicSilence", true),
                           carRate: int("duylMicCarRate", 0), carChannels: int("duylMicCarChannels", 0),
                           encoding: int("duylMicEncoding", 0),
                           carTrigger: int("duylMicCarTrigger", 0))
    }
    var sourceLabel: String { ["自动", "车机麦克风", "手机麦克风"][min(2, max(0, source))] }
    var effectiveCarRate: Int { carRate == 0 ? 16000 : carRate }
    var effectiveCarChannels: Int { carChannels == 0 ? 1 : carChannels }
    static let carTriggerLabels = ["VR运行+MIC车机", "VR运行+MIC AEC左", "全部模块运行", "VR运行+MIC AEC右", "不触发（旧）", "含模块0全表", "headswap七模块", "VR首位+MIC手机"]
    var carTriggerLabel: String { Self.carTriggerLabels[min(7, max(0, carTrigger))] }
}

/// One auto-test combination. Canonical order (evidence-based):
/// car mic first (OpenXPlay route, no record session), then phone
/// default+built-in (Crelay form), voiceChat, voiceChat+echo,
/// default+system input.
struct MicCombo: Equatable {
    let id: Int
    let label: String
    let isCar: Bool
    let voiceChat: Bool
    let voiceProcessing: Bool
    let builtInInput: Bool
    static let canonical: [MicCombo] = [
        MicCombo(id: 0, label: "车机麦克风", isCar: true, voiceChat: false, voiceProcessing: false, builtInInput: false),
        MicCombo(id: 1, label: "手机麦 default+内置", isCar: false, voiceChat: false, voiceProcessing: false, builtInInput: true),
        MicCombo(id: 2, label: "手机麦 voiceChat+内置", isCar: false, voiceChat: true, voiceProcessing: false, builtInInput: true),
    ]
    static func manualPhone(_ settings: MicSettings) -> MicCombo {
        let modeLabel = ["default", "voiceChat", "voiceChat+回声消除"][min(2, max(0, settings.sessionMode))]
        return MicCombo(id: 10, label: "手机麦手动（\(modeLabel)+\(settings.input == 0 ? "内置" : "系统输入")）",
                        isCar: false, voiceChat: settings.sessionMode >= 1,
                        voiceProcessing: settings.sessionMode == 2, builtInInput: settings.input == 0)
    }
    /// Ordered combos for one uplink: last-good first when rotating.
    static func ordered(settings: MicSettings) -> (combos: [MicCombo], rotating: Bool) {
        switch settings.source {
        case 1: return ([canonical[0]], false)
        case 2: return ([manualPhone(settings)], false)
        default:
            // 1.10.0 migration: 1.9.9 marked default+system-input
            // (id 4) as last-good from packet count alone while its
            // route was CarAudio silence; clear that false hit once.
            let defaults = UserDefaults.standard
            if !defaults.bool(forKey: "duylMicLastGoodV1100") {
                defaults.set(true, forKey: "duylMicLastGoodV1100")
                if defaults.object(forKey: "duylMicLastGood") as? Int == 4 {
                    defaults.removeObject(forKey: "duylMicLastGood")
                }
            }
            // 1.10.7: combos trimmed to three (car / default+built-in /
            // voiceChat+built-in); clear last-good pointing at the
            // deleted echo-cancel (3) / system-input (4) combos.
            if let stale = defaults.object(forKey: "duylMicLastGood") as? Int, stale == 3 || stale == 4 {
                defaults.removeObject(forKey: "duylMicLastGood")
            }
            let lastGood = defaults.object(forKey: "duylMicLastGood") as? Int
            var list = canonical
            if let lastGood, let hit = canonical.first(where: { $0.id == lastGood }) {
                list = [hit] + canonical.filter { $0.id != lastGood }
            }
            return settings.autoTest ? (list, true) : ([list[0]], false)
        }
    }
}

/// On-demand mono PCM/Opus capture for a negotiated voice uplink. All state is main-thread.
/// Music streams never request microphone permission or activate recording.
final class NativeMicrophone {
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
    // 1.9.9: source/combo rotation. Cursor survives TEARDOWN so
    // the next SETUP tries the next combo when this uplink died
    // before a hit; reset on hit.
    private let settings = MicSettings.load()
    private var combos: [MicCombo] = []
    private var rotating = false
    private var comboIndex = 0
    private var comboStartedAt = 0.0
    private var packetsAtComboStart = 0
    private var hitMarked = false
    // 1.10.1: start failure advances the cursor but does not
    // burn the next combo in the same SETUP (1.10.0 log: five
    // combos exhausted within ~1 s, then stuck on the last).
    private var deferredAdvance = false
    private var watchdog: DispatchSourceTimer?
    private var carFrames = 0
    private var carBytes = 0
    private var carPeak = 0
    private var carLoggedAt = 0.0
    // 1.10.0: hit requires audible level, not packet count alone
    // (1.9.9 false hit: CarAudio loop fed 2500 silent packets).
    private var comboPeak = 0
    private static let hitPeakThreshold = 256 // ~-42 dBFS, quiet speech
    private var tapBuffers = 0
    private var tapDropped = 0
    private var converterOutFrames = 0
    private var activeCounted = false
    private var sessionObservers: [NSObjectProtocol] = []
    // 1.10.0: parked capture engine survives TEARDOWN->re-SETUP
    // so the next uplink reuses a running tap instead of paying
    // full session/engine setup (~200-700 ms) while the iPhone
    // tears the stream down in ~100-200 ms (built-in combos in
    // the 1.9.9 log reached 采集中 only as the stream died).
    private static weak var tapSink: NativeMicrophone?
    private static var parkedEngine: AVAudioEngine?
    private static var parkedComboID = -1
    private static var parkedExpiry: DispatchWorkItem?
    private static let tapSlots = DispatchSemaphore(value: 4)
    // 1.10.3: cursor by combo id, nil = start at combos[0]
    // (last-good first). The old index cursor overrode the
    // last-good ordering, so every round re-paid failed combos.
    private static var rotationCursorID: Int?
    /// Trigger variants confirmed no-ch5 this app session:
    /// never wait on them again (800 ms probe only once).
    private static var confirmedNoCh5Variants: Set<Int> = []
    private static var carMicSilentHintLogged = false
    /// 1.10.2: set by NativeReceiver; sends MODULE_STATUS
    /// VR-running trigger so the head unit streams ch5 mic PCM.
    static var carMicTrigger: ((Int, Bool) -> Void)?
    private var carTriggerVariant = 0
    private var carTriggerActive = false
    /// Variant for this car attempt: auto-test rotates variants
    /// across attempts (persisted cursor); manual uses setting.
    private func nextCarTriggerVariant() -> Int {
        guard rotating else { return settings.carTrigger }
        let d = UserDefaults.standard
        let cursor = d.object(forKey: "duylMicCarTriggerCursor") as? Int ?? 0
        return min(7, max(0, cursor))
    }
    private func advanceCarTriggerVariant() {
        guard rotating else { return }
        let d = UserDefaults.standard
        let cursor = d.object(forKey: "duylMicCarTriggerCursor") as? Int ?? 0
        d.set((cursor + 1) % 8, forKey: "duylMicCarTriggerCursor")
    }
    private static let rotationLock = NSLock()
    private var combo: MicCombo { combos[min(comboIndex, max(0, combos.count - 1))] }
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
        let ordered = MicCombo.ordered(settings: settings)
        combos = ordered.combos; rotating = ordered.rotating
        deferredAdvance = false
        Self.rotationLock.lock()
        comboIndex = rotating ? (combos.firstIndex { $0.id == Self.rotationCursorID } ?? 0) : 0
        Self.rotationLock.unlock()
        markStep("SETUP 启动")
        onLog?("麦克风来源：\(settings.sourceLabel)，自动测试\(rotating ? "开" : "关")，组合顺序：\(combos.map(\.label).joined(separator: " → "))，本轮从「\(combo.label)」开始")
        // 1.9.6: uplink socket + silence keepalive start at SETUP,
        // before permission/capture: the phone tore the stream
        // down before the first real packet could ever be sent.
        if !connectionStarted { connection.start(queue: uplinkQueue); connectionStarted = true }
        if settings.silenceKeepalive { startSilenceKeepalive() }
        startWatchdog()
        startCombo(gen: gen)
    }
    /// Start the current combo: car mic waits for ch5 PCM (no
    /// record session at all); phone mic goes through permission.
    private func startCombo(gen: Int) {
        comboStartedAt = ProcessInfo.processInfo.systemUptime
        packetsAtComboStart = sentPackets
        hitMarked = false
        comboPeak = 0; tapBuffers = 0; tapDropped = 0; converterOutFrames = 0
        markStep("组合开始（\(combo.label)）")
        onLog?("麦克风组合开始：「\(combo.label)」（\(comboIndex + 1)/\(combos.count)）")
        DispatchQueue.main.async { self.onState?(false, "组合「\(self.combo.label)」测试中") }
        if combo.isCar {
            state = .capturing
            markStep("车机麦等待 ch5 数据")
            carTriggerVariant = nextCarTriggerVariant()
            carTriggerActive = true
            Self.carMicTrigger?(carTriggerVariant, true)
            onLog?("车机麦克风：已发 MODULE_STATUS 触发变体\(carTriggerVariant)「\(MicSettings.carTriggerLabels[carTriggerVariant])」（VR=运行），不激活手机录音会话，等待 CarLife ch5 PCM（假定 s16le \(settings.effectiveCarRate)Hz \(settings.effectiveCarChannels)声道），800ms 无 ch5 数据判失败切手机组合（触发保持后台监听，迟到 ch5 切回）")
            return
        }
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
                    self.failComboInRound(reason: "权限被拒绝")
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
        timer.schedule(deadline: .now(), repeating: 0.02)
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
                self.onLog?("麦克风静音保活已开始（组合「\(self.combo.label)」，防 iPhone 立即拆流）")
            }
            self.connection.send(content: wire, completion: .contentProcessed { _ in })
        }
        timer.resume()
        silenceTimer = timer
    }
    static func describeForTest(_ format: AVAudioFormat) -> String { describe(format) }
    static func discardParkedForTest() { discardParked(); tapSink = nil }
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
        if format.isOpus, opusEncoder == nil {
            do { opusEncoder = try NativeOpusEncoder(rate: rate) } catch {
                recordFailure()
                onLog?("无法启动麦克风：Opus 编码器构造失败（\(rate) Hz，帧长 \(rate / 50)）：\(error.localizedDescription)")
                failComboInRound(reason: "Opus 编码器构造失败")
                return
            }
        }
        // 1.9.9: one attempt per combo; rotation (not an internal
        // ladder) covers mode/input factors. Tap format nil +
        // lazy converter fixes from 1.9.1 stay in the attempt.
        // 1.10.0: .capturing before the attempt so tap buffers
        // arriving during engine start are not dropped by the
        // state gate (1.9.9 built-in combos: 采集中 logged only
        // as TEARDOWN landed, zero real packets).
        state = .capturing
        do {
            try startCaptureAttempt(label: combo.label, voiceChat: combo.voiceChat, voiceProcessing: combo.voiceProcessing)
            Self.consecutiveFailures = 0
            if !activeCounted { Self.changeActiveCaptures(1); activeCounted = true }
            markStep("采集中（\(combo.label)）")
            onLog?("手机麦克风采集中：「\(combo.label)」\(format.name) \(rate) Hz 单声道，20ms/包喂回 CarPlay 会话")
            let detail = "「\(combo.label)」\(format.name) \(rate) Hz"
            DispatchQueue.main.async { self.onState?(true, detail) }
        } catch {
            recordFailure()
            onLog?("麦克风组合「\(combo.label)」启动失败：\(error.localizedDescription)")
            teardownEngine()
            failComboInRound(reason: "采集启动失败")
        }
    }
    /// Watchdog: hit = >=25 real packets (0.5 s) in this combo;
    /// fail = 3 s with no real packet. Rotation only; manual
    /// source/factors never rotate.
    private func startWatchdog() {
        guard watchdog == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: uplinkQueue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in
            guard let self, self.state == .starting || self.state == .capturing else { return }
            let real = self.sentPackets - self.packetsAtComboStart
            let peak = self.comboPeak
            if !self.hitMarked, real >= 25, peak >= Self.hitPeakThreshold {
                self.hitMarked = true
                if (0...4).contains(self.combo.id) {
                    UserDefaults.standard.set(self.combo.id, forKey: "duylMicLastGood")
                }
                Self.rotationLock.lock(); Self.rotationCursorID = nil; Self.rotationLock.unlock()
                self.onLog?("麦克风自动测试命中组合：「\(self.combo.label)」（真实包 \(real)，峰值电平 \(peak)/32768，已记为上次成功组合）")
                let detail = "「\(self.combo.label)」已喂回 \(self.sentPackets) 包"
                DispatchQueue.main.async { self.onState?(true, detail) }
                return
            }
            guard self.rotating, !self.hitMarked, !self.deferredAdvance else { return }
            let elapsed = ProcessInfo.processInfo.systemUptime - self.comboStartedAt
            // 1.10.3: car probe is 800 ms, not 3 s (first voice
            // of every round stalled the full 3 s, 1.10.2 log);
            // a variant already confirmed no-ch5 this session
            // fails immediately. Trigger stays on in background
            // and late ch5 switches back (feedCarPCM).
            let carProbe = Self.confirmedNoCh5Variants.contains(self.carTriggerVariant) ? 0.0 : 0.8
            let limit = self.combo.isCar && real == 0 ? carProbe : (real >= 25 && peak < Self.hitPeakThreshold ? 1.2 : 3.0)
            if elapsed >= limit, real == 0 || peak < Self.hitPeakThreshold {
                let reason = self.combo.isCar && real == 0
                    ? "800ms 无 ch5 数据（车机未送/未触发 VR，触发保持后台监听）"
                    : (real == 0 ? "3 秒无真实包（峰值 \(peak)）" : "1.2 秒只有静音包（真实包 \(real)，峰值 \(peak)/32768 低于命中阈值 \(Self.hitPeakThreshold)，疑 CarAudio 自环）")
                self.advanceCombo(reason: reason)
            }
        }
        timer.resume()
        watchdog = timer
    }
    /// Move to the next combo, or stop on the last one. Phone
    /// capture is torn down first; car combo never held a session.
    private func advanceCombo(reason: String) {
        guard state != .stopped else { return }
        if carTriggerActive, combo.isCar, carFrames == 0 {
            // 1.10.3: keep VR trigger on in background; late ch5
            // switches back to car combo. Variant confirmed
            // no-ch5 this session, never waited on again.
            Self.confirmedNoCh5Variants.insert(carTriggerVariant)
            advanceCarTriggerVariant()
            onLog?("车机麦触发变体\(carTriggerVariant) 本会话确认无 ch5，后续不再等待，下次车机尝试试变体\(nextCarTriggerVariant())「\(MicSettings.carTriggerLabels[nextCarTriggerVariant()])」；触发保持后台监听")
            // 1.10.6 OpenXPlay silent-mic hint: car mic silent
            // can mean the iPhone is still on the car's
            // Bluetooth; surface it once per session.
            if !Self.carMicSilentHintLogged {
                Self.carMicSilentHintLogged = true
                onLog?("车机麦克风无声提示（OpenXPlay 同款判别）：若连发语音仍无 ch5 数据，断开 iPhone 与车机蓝牙后重试")
            }
        } else if carTriggerActive {
            Self.carMicTrigger?(carTriggerVariant, false)
            carTriggerActive = false
        }
        onLog?("麦克风组合「\(combo.label)」结束判别：真实包 \(sentPackets - packetsAtComboStart)，峰值电平 \(comboPeak)/32768，tap buffer \(tapBuffers)（丢弃 \(tapDropped)），转换输出 \(converterOutFrames) 帧")
        teardownEngine()
        if activeCounted { Self.changeActiveCaptures(-1); activeCounted = false }
        guard rotating, comboIndex + 1 < combos.count else {
            onLog?("麦克风组合「\(combo.label)」失败（\(reason)），\(rotating ? "全部组合已试完，下轮 SETUP 从头再试" : "手动选择不轮换")")
            DispatchQueue.main.async { self.onState?(false, "组合「\(self.combo.label)」失败：\(reason)") }
            if rotating { Self.rotationLock.lock(); Self.rotationCursorID = nil; Self.rotationLock.unlock() }
            // Stay alive on silence keepalive if enabled; else stop.
            if settings.silenceKeepalive { state = .capturing } else { stopOnQueue() }
            return
        }
        onLog?("麦克风组合「\(combo.label)」失败（\(reason)），自动切下一组合")
        comboIndex += 1
        Self.rotationLock.lock(); Self.rotationCursorID = combos[comboIndex].id; Self.rotationLock.unlock()
        state = .starting
        generation += 1
        startCombo(gen: generation)
    }
    /// 1.10.5: start failure rotates inside the same SETUP
    /// (silence keepalive covers the gap) instead of wasting
    /// the whole voice message on one combo (16:20 log:
    /// cannotInterruptOthers on default+built-in, next combo
    /// only on the next SETUP). Each combo is tried at most
    /// once per SETUP because comboIndex only moves forward.
    private func failComboInRound(reason: String) {
        if rotating, comboIndex + 1 < combos.count {
            onLog?("麦克风组合「\(combo.label)」启动失败（\(reason)），本条语音内立即切下一组合")
            advanceCombo(reason: reason)
        } else {
            deferCombo(reason: reason)
        }
    }
    /// 1.10.1: start failure (cannotInterruptOthers etc.) must
    /// not chain-burn every combo inside one SETUP: advance the
    /// cursor, keep silence keepalive alive, try the next combo
    /// on the next SETUP; after the last combo the next round
    /// restarts from the first instead of sticking on the last.
    private func deferCombo(reason: String) {
        guard state != .stopped else { return }
        onLog?("麦克风组合「\(combo.label)」结束判别：真实包 \(sentPackets - packetsAtComboStart)，峰值电平 \(comboPeak)/32768，tap buffer \(tapBuffers)（丢弃 \(tapDropped)），转换输出 \(converterOutFrames) 帧")
        teardownEngine()
        if activeCounted { Self.changeActiveCaptures(-1); activeCounted = false }
        deferredAdvance = true
        if rotating, comboIndex + 1 < combos.count {
            onLog?("麦克风组合「\(combo.label)」失败（\(reason)），不在本轮连跳，下次 SETUP 试下一组合")
            comboIndex += 1
            Self.rotationLock.lock(); Self.rotationCursorID = combos[comboIndex].id; Self.rotationLock.unlock()
            DispatchQueue.main.async { self.onState?(false, "组合「\(self.combo.label)」待下次 SETUP 测试") }
        } else if rotating {
            onLog?("麦克风组合「\(combo.label)」失败（\(reason)），全部组合已试完，下轮 SETUP 从头再试")
            Self.rotationLock.lock(); Self.rotationCursorID = nil; Self.rotationLock.unlock()
            DispatchQueue.main.async { self.onState?(false, "全部组合已试完，下轮从头再试") }
        } else {
            onLog?("麦克风组合「\(combo.label)」失败（\(reason)），手动选择不轮换")
            DispatchQueue.main.async { self.onState?(false, "组合「\(self.combo.label)」失败：\(reason)") }
        }
        if settings.silenceKeepalive { state = .capturing } else { stopOnQueue() }
    }
    /// 1.9.9: head-unit mic PCM (CarLife ch5 VR / 0x24). Payload
    /// assumed s16le at the configured rate/channels (auto =
    /// 16 kHz mono, Baidu VR form); downmix + linear resample to
    /// the uplink rate, 20 ms packets. Counted/logged even when
    /// the current combo is phone, so a car test shows data.
    func feedCarPCM(_ data: Data, channel: Int, id: Int) {
        uplinkQueue.async { [weak self] in
            guard let self else { return }
            self.carFrames += 1; self.carBytes += data.count
            let channels = self.settings.effectiveCarChannels
            let frameBytes = channels * 2
            guard data.count >= frameBytes else { return }
            var mono: [Int16] = []
            mono.reserveCapacity(data.count / frameBytes)
            data.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                for frame in 0..<(data.count / frameBytes) {
                    var sum = 0
                    for ch in 0..<channels {
                        let i = frame * frameBytes + ch * 2
                        sum += Int(Int16(bitPattern: UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8))
                    }
                    let value = sum / channels
                    mono.append(Int16(clamping: value))
                    self.carPeak = max(self.carPeak, abs(value))
                    if self.combo.isCar { self.comboPeak = max(self.comboPeak, abs(value)) }
                }
            }
            let now = ProcessInfo.processInfo.systemUptime
            if self.carFrames == 1 || now - self.carLoggedAt >= 2 {
                self.carLoggedAt = now
                self.onLog?("车机麦克风数据：ch\(channel) id=\(id) 累计 \(self.carFrames) 帧 \(self.carBytes) 字节，峰值电平 \(self.carPeak)/32768\(self.carPeak == 0 ? "（静音）" : "")，当前组合「\(self.combo.label)」")
                self.carPeak = 0
            }
            // 1.10.3: late ch5 while a phone combo runs (trigger
            // kept on in background) switches back to car combo.
            if self.state == .capturing, !self.combo.isCar, self.carTriggerActive,
               self.rotating, self.carPeak > 0,
               let carIndex = self.combos.firstIndex(where: { $0.isCar }) {
                self.onLog?("车机麦 ch5 迟到数据（峰值 \(self.carPeak)/32768），切回车机麦克风组合")
                self.teardownEngine()
                if self.activeCounted { Self.changeActiveCaptures(-1); self.activeCounted = false }
                self.comboIndex = carIndex
                self.comboStartedAt = ProcessInfo.processInfo.systemUptime
                self.packetsAtComboStart = self.sentPackets
                self.hitMarked = false
                self.comboPeak = self.carPeak
                self.tapBuffers = 0; self.tapDropped = 0; self.converterOutFrames = 0
                Self.rotationLock.lock(); Self.rotationCursorID = self.combos[carIndex].id; Self.rotationLock.unlock()
            }
            guard self.state == .capturing, self.combo.isCar else { return }
            let inRate = self.settings.effectiveCarRate
            let outCount = max(1, mono.count * self.rate / inRate)
            for i in 0..<outCount {
                let sample = mono[min(mono.count - 1, i * inRate / self.rate)]
                let bits = UInt16(bitPattern: sample)
                self.pending.append(UInt8(truncatingIfNeeded: bits >> 8))
                self.pending.append(UInt8(truncatingIfNeeded: bits))
            }
            self.flushPending()
        }
    }
    /// Encode + seal 20 ms packets from pending big-endian PCM.
    private func flushPending() {
        let frames = rate / 50, bytes = frames * 2
        while pending.count >= bytes {
            let pcm = Data(pending.prefix(bytes))
            pending.removeFirst(bytes)
            do {
                let payload: Data
                if let opusEncoder {
                    guard let encoded = try opusEncoder.encode(pcm) else { continue }
                    payload = encoded
                } else { payload = pcm }
                let wire = try packetizer.seal(payload, frames: UInt32(frames))
                sentPackets += 1
                lastRealPacketAt = ProcessInfo.processInfo.systemUptime
                if sentPackets == 1 || sentPackets % 250 == 0 {
                    onLog?("麦克风已喂回 \(sentPackets) 包（组合「\(combo.label)」，\(rate) Hz \(format.name)，峰值电平 \(comboPeak)/32768）")
                }
                connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                    if error != nil { self?.stop() }
                })
            } catch {
                failures += 1
                if failures <= 3 { onLog?("麦克风编码失败：\(error.localizedDescription)") }
            }
        }
    }
    /// 1.10.1: OSStatus 560557684 cannotInterruptOthers — while
    /// WeChat is recording, setCategory/setActive that would
    /// interrupt it is refused (1.10.0 log: two combos died on
    /// it). Degrade instead of dying: keep current category if
    /// already playAndRecord (activate only), else desired
    /// category, then +duckOthers, then 300 ms retries (max 3).
    /// Every step is logged; only the final error is thrown.
    static func isCannotInterruptOthers(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.code == 560557684 // AVAudioSessionErrorCode.cannotInterruptOthers
    }
    #if os(iOS)
    static func activateCaptureSession(label: String, voiceChat: Bool, mixWithOthers: Bool,
                                       defaultToSpeaker: Bool, builtInInput: Bool,
                                       log: ((String) -> Void)?) throws {
        let session = AVAudioSession.sharedInstance()
        log?("麦克风会话现状（\(label)）：类别 \(session.category.rawValue)，模式 \(session.mode.rawValue)，选项 \(session.categoryOptions.rawValue)，其他音频播放中=\(session.isOtherAudioPlaying)，secondaryAudioShouldBeSilencedHint=\(session.secondaryAudioShouldBeSilencedHint)，输入路由=\(session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ","))")
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP]
        if mixWithOthers { options.insert(.mixWithOthers) }
        if defaultToSpeaker { options.insert(.defaultToSpeaker) }
        func preferBuiltIn(_ phase: String) {
            guard builtInInput else { return }
            guard let builtIn = (session.availableInputs ?? []).first(where: { $0.portType == .builtInMic }) else {
                log?("麦克风选内置输入（\(label)，\(phase)）：可用输入无内置麦克风")
                return
            }
            do {
                try session.setPreferredInput(builtIn)
                // 1.10.5: input alone was ignored while WeChat held
                // the session (route stayed CarAudio, tap peak 3);
                // also pin the built-in data source (bottom mic).
                let sources = builtIn.dataSources ?? []
                if let source = sources.first(where: { $0.orientation == .bottom }) ?? sources.first {
                    try builtIn.setPreferredDataSource(source)
                    log?("麦克风选内置输入（\(label)，\(phase)）：setPreferredInput+数据源「\(source.dataSourceName)」成功，路由=\(session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ","))")
                } else {
                    log?("麦克风选内置输入（\(label)，\(phase)）：setPreferredInput 成功，无数据源可选，路由=\(session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ","))")
                }
            } catch {
                log?("麦克风选内置输入失败（\(label)，\(phase)）：\(error.localizedDescription)")
            }
        }
        func attempt(_ name: String, _ body: () throws -> Void) -> Error? {
            do { try body(); preferBuiltIn("激活后复选"); log?("麦克风会话激活成功（\(label)：\(name)）"); return nil }
            catch {
                log?("麦克风会话激活失败（\(label)：\(name)）：\(error.localizedDescription)\(isCannotInterruptOthers(error) ? "（cannotInterruptOthers，其他应用录音占用）" : "")")
                return error
            }
        }
        // Already playAndRecord (e.g. WeChat holds it): do not
        // change category/mode at all, just activate alongside.
        if session.category == .playAndRecord {
            preferBuiltIn("激活前")
            if attempt("保持现类别仅激活", { try session.setActive(true) }) == nil { return }
        }
        var lastError: Error?
        lastError = attempt("目标类别 playAndRecord/\(voiceChat ? "voiceChat" : "default")") {
            try session.setCategory(.playAndRecord, mode: voiceChat ? .voiceChat : .default, options: options)
            preferBuiltIn("激活前")
            try session.setActive(true)
            preferBuiltIn("激活后")
        }
        if lastError == nil { return }
        if let first = lastError, !isCannotInterruptOthers(first) { throw first }
        guard lastError != nil else { throw ProtocolError.malformed(CWL("麦克风会话激活失败")) }
        // Keep-current-category activation as a fallback rung.
        if session.category == .playAndRecord,
           attempt("降级保持现类别激活", { try session.setActive(true) }) == nil { return }
        lastError = attempt("降级加 duckOthers") {
            try session.setCategory(.playAndRecord, mode: voiceChat ? .voiceChat : .default,
                                    options: options.union(.duckOthers))
            preferBuiltIn("激活前")
            try session.setActive(true)
            preferBuiltIn("激活后")
        }
        if lastError == nil { return }
        for retry in 1...3 {
            Thread.sleep(forTimeInterval: 0.3)
            lastError = attempt("延迟 300ms 重试 \(retry)/3") {
                try session.setCategory(.playAndRecord, mode: voiceChat ? .voiceChat : .default,
                                        options: options.union(.duckOthers))
                preferBuiltIn("重试")
                try session.setActive(true)
            }
            if lastError == nil { return }
            if let error = lastError, !isCannotInterruptOthers(error) { throw error }
        }
        throw lastError ?? ProtocolError.malformed(CWL("麦克风会话激活失败"))
    }
    /// After setPreferredInput(builtInMic) the route can lag:
    /// give the system up to ~1 s (route-change notification is
    /// logged by observers) before judging CarAudio self-loop.
    static func waitForBuiltInRoute(label: String, log: ((String) -> Void)?) -> Bool {
        let session = AVAudioSession.sharedInstance()
        func ports() -> [AVAudioSession.Port] { session.currentRoute.inputs.map(\.portType) }
        if ports().contains(.builtInMic) { return true }
        guard ports().contains(.carAudio) else { return false }
        log?("麦克风输入路由暂为 CarAudio（\(label)），等待系统切换到内置麦克风…")
        for step in 1...10 {
            Thread.sleep(forTimeInterval: 0.1)
            if step == 5,
               let builtIn = (session.availableInputs ?? []).first(where: { $0.portType == .builtInMic }) {
                try? session.setPreferredInput(builtIn)
            }
            if ports().contains(.builtInMic) {
                log?("麦克风输入路由已切换到内置麦克风（\(label)，等待 \(step * 100)ms）")
                return true
            }
        }
        log?("麦克风输入路由等待 1 秒仍为 CarAudio（\(label)），判自环无效")
        return false
    }

    /// 1.10.4: CarAudio in the route is not by itself a
    /// self-loop verdict. 1.10.3 prewarm activated the session
    /// at connect time and the route then read CarAudio-only,
    /// so the parked-reuse path threw instantly and discarded
    /// the engine (16:11 log, zero packets all round) although
    /// 1.10.2 phone capture worked. Invalid only when no
    /// built-in mic exists in availableInputs at all; when one
    /// exists, prefer it, wait for the switch, and otherwise
    /// let tap buffers + peak level judge (watchdog rotation).
    static func routeIsSelfLoopInvalid(label: String, log: ((String) -> Void)?) -> Bool {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute.inputs.map(\.portType)
        let available = (session.availableInputs ?? []).map(\.portType)
        log?("麦克风输入路由判别（\(label)）：路由=\(route.map(\.rawValue).joined(separator: ","))，可用输入=\(available.map(\.rawValue).joined(separator: ","))")
        if route.contains(.builtInMic) || !route.contains(.carAudio) { return false }
        guard available.contains(.builtInMic) else {
            log?("麦克风输入路由为 CarAudio 且无内置麦克风可用（\(label)），判自环无效")
            return true
        }
        if let builtIn = (session.availableInputs ?? []).first(where: { $0.portType == .builtInMic }) {
            try? session.setPreferredInput(builtIn)
        }
        if waitForBuiltInRoute(label: label, log: log) { return false }
        log?("麦克风输入路由仍含 CarAudio 但内置麦克风可用（\(label)），不判无效，以 tap buffer 与峰值电平判别")
        return false
    }
    #endif
    private func startCaptureAttempt(label: String, voiceChat: Bool, voiceProcessing: Bool) throws {
        // 1.10.0: reuse a parked running capture for the same
        // combo across TEARDOWN->re-SETUP; real packets flow
        // immediately instead of after full session/engine setup.
        if let parked = Self.parkedEngine, Self.parkedComboID == combo.id {
            #if os(iOS)
            // 1.10.4: prewarm no longer activates the session, so
            // a parked prewarmed engine is built but not running;
            // activate at SETUP time (the 1.10.2 proven moment),
            // then judge the route with the shared criterion.
            if !parked.isRunning {
                let route = UserDefaults.standard.object(forKey: "duylAudioRoute") as? Int ?? 0
                try Self.activateCaptureSession(label: label, voiceChat: voiceChat,
                                                mixWithOthers: settings.mixWithOthers,
                                                defaultToSpeaker: route == 2,
                                                builtInInput: combo.builtInInput, log: onLog)
            }
            if Self.routeIsSelfLoopInvalid(label: label, log: onLog) {
                Self.discardParked()
                throw ProtocolError.malformed(CWL("麦克风输入路由为 CarAudio 自环且无内置麦克风可用，组合「\(label)」判无效"))
            }
            #if os(iOS)
            // 1.10.5: a parked/prewarmed engine built under the
            // CarAudio route captures self-loop silence (peak 3,
            // 16:22 log) even after preferring built-in; if the
            // route is still CarAudio-only, discard it and fall
            // through to a fresh engine built after the switch.
            let routePorts = AVAudioSession.sharedInstance().currentRoute.inputs.map(\.portType)
            let discardForRoute = combo.builtInInput && routePorts.contains(.carAudio) && !routePorts.contains(.builtInMic)
            #else
            let discardForRoute = false
            #endif
            if discardForRoute {
                onLog?("麦克风停放引擎路由仍为 CarAudio（组合「\(label)」），丢弃停放引擎、路由切换后重建采集引擎")
                Self.discardParked()
            } else {
            if !parked.isRunning {
                parked.prepare()
                try parked.start()
            }
            Self.parkedExpiry?.cancel(); Self.parkedExpiry = nil
            Self.parkedEngine = nil; Self.parkedComboID = -1
            engine = parked
            installedTap = true
            Self.tapSink = self
            registerSessionObservers()
            if !connectionStarted { connection.start(queue: uplinkQueue); connectionStarted = true }
            markStep("复用已运行采集（\(label)）")
            onLog?("麦克风复用跨 SETUP 保持的采集引擎（组合「\(label)」，引擎运行中=\(engine.isRunning)），真实包立即喂回")
            return
            }
            #endif
        }
        Self.discardParked()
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
        markStep("设置会话类别（\(label)）")
        try Self.activateCaptureSession(label: label, voiceChat: voiceChat,
                                        mixWithOthers: settings.mixWithOthers,
                                        defaultToSpeaker: route == 2,
                                        builtInInput: combo.builtInInput, log: onLog)
        try? session.setPreferredSampleRate(Double(rate))
        try? session.setPreferredIOBufferDuration(0.02)
        let available = session.availableInputs ?? []
        markStep("激活音频会话（\(label)）")
        // 1.9.8: no input route = nothing to capture; fail this
        // attempt (next rung / silence keepalive) instead of
        // walking into engine.prepare with no nodes (below).
        guard session.isInputAvailable else {
            throw ProtocolError.malformed(CWL("麦克风输入不可用（档位 \(label)）"))
        }
        onLog?("麦克风会话：档位 \(label)，session 采样率 \(Int(session.sampleRate)) Hz，输入可用=\(session.isInputAvailable)，输入路由=\(session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ","))，可用输入=\(available.map { $0.portType.rawValue }.joined(separator: ","))")
        // 1.10.0: CarAudio input is our own virtual accessory
        // (self-loop silence, 1.9.9 false hit); never a real mic.
        if Self.routeIsSelfLoopInvalid(label: label, log: onLog) {
            throw ProtocolError.malformed(CWL("麦克风输入路由为 CarAudio 自环且无内置麦克风可用，组合「\(label)」判无效"))
        }
        registerSessionObservers()
        if voiceProcessing, #available(iOS 13.0, *) {
            markStep("开启回声消除（\(label)）")
            do { try engine.inputNode.setVoiceProcessingEnabled(true) }
            catch { onLog?(CWL("麦克风回声消除不可用，普通采集：{1}", [String(describing: error.localizedDescription)])) }
        }
        #endif
        // 1.9.8 confirmed crash: engine.prepare() before any node
        // was instantiated throws an uncatchable NSException
        // (avfaudio: inputNode != nullptr || outputNode != nullptr).
        // Instantiate and use inputNode first: read its format,
        // validate it, install the tap — only then prepare.
        markStep("实例化输入节点（\(label)）")
        let inputNode = engine.inputNode
        _ = engine.mainMixerNode
        var input = inputNode.outputFormat(forBus: 0)
        // 1.10.5: voice processing settles asynchronously; the
        // format read right after enabling it was 0Hz (16:21
        // log) and killed the combo. Wait up to 500 ms.
        for _ in 1...5 where input.sampleRate <= 0 || input.channelCount == 0 {
            Thread.sleep(forTimeInterval: 0.1)
            input = inputNode.outputFormat(forBus: 0)
        }
        if Self.cycleLogDue() {
            onLog?("麦克风输入格式（档位 \(label)）：\(Self.describe(input))")
        }
        guard input.sampleRate > 0, input.channelCount > 0 else {
            throw ProtocolError.malformed(CWL("麦克风输入格式无效 \(Self.describe(input))"))
        }
        if !connectionStarted { connection.start(queue: uplinkQueue); connectionStarted = true }
        markStep("安装 tap（\(label)）")
        installTap()
        markStep("引擎 prepare（\(label)）")
        engine.prepare()
        markStep("引擎 start（\(label)）")
        try engine.start()
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.uplinkQueue.async { self.handleConfigurationChange() }
        }
    }
    private func registerSessionObservers() {
        guard sessionObservers.isEmpty else { return }
        #if os(iOS)
        let center = NotificationCenter.default
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.intValue ?? -1
            self?.onLog?("麦克风会话中断通知：type=\(type)（0=开始 1=结束）")
        })
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.intValue ?? -1
            let inputs = AVAudioSession.sharedInstance().currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
            self?.onLog?("麦克风会话路由变化：reason=\(reason)，输入路由=\(inputs)")
        })
        #endif
    }
    private func installTap() {
        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
        Self.tapSink = self
        Self.installTap(on: engine)
        installedTap = true
    }
    private static func installTap(on engine: AVAudioEngine) {
        let slots = Self.tapSlots
        // format nil = the input node's actual hardware format.
        // Passing the queried format is what produced 'fmt?' on
        // engine.start after voice processing changed it.
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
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
            // Forward via the static sink so a parked engine's
            // tap feeds whichever uplink instance is current.
            guard let sink = NativeMicrophone.tapSink else { slots.signal(); return }
            sink.uplinkQueue.async {
                defer { slots.signal() }
                sink.handleTapBuffer(copy)
            }
        }
    }
    /// 1.10.3: prewarm phone capture on CarPlay connect so the
    /// first voice SETUP feeds real packets immediately instead
    /// of paying session/engine setup (~300-700 ms) while the
    /// iPhone tears the uplink down. Parked like a TEARDOWN
    /// survivor; mixWithOthers so WeChat can interrupt it.
    /// Failure is silent (log only), never blocks connection.
    static func prewarmCapture(log: ((String) -> Void)?) {
        #if os(iOS)
        let settings = MicSettings.load()
        guard settings.source != 1, parkedEngine == nil, !hasActiveCapture,
              AVAudioSession.sharedInstance().recordPermission == .granted else { return }
        let lastGood = UserDefaults.standard.object(forKey: "duylMicLastGood") as? Int
        let combo = MicCombo.canonical.first { $0.id == lastGood && !$0.isCar && !$0.voiceProcessing }
            ?? MicCombo.canonical[1]
        do {
            // 1.10.4: build only. 1.10.3 prewarm activated
            // playAndRecord at connect time; the route then
            // locked to CarAudio-only and the first phone combo
            // was judged self-loop invalid (16:11 log), a
            // regression vs 1.10.2. Session activation stays at
            // SETUP time; prewarm only saves engine/tap setup.
            let engine = AVAudioEngine()
            _ = engine.inputNode; _ = engine.mainMixerNode
            installTap(on: engine)
            engine.prepare()
            parkedEngine = engine; parkedComboID = combo.id
            let work = DispatchWorkItem {
                guard parkedEngine === engine else { return }
                discardParked()
                log?("麦克风预热引擎到期丢弃（未激活会话，不动音频会话）")
            }
            parkedExpiry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 180, execute: work)
            log?("麦克风采集已预热待命（组合「\(combo.label)」，仅建引擎未激活会话），SETUP 时激活并启动")
        } catch {
            log?("麦克风预热失败（不影响连接）：\(error.localizedDescription)")
        }
        #endif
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
        for observer in sessionObservers { NotificationCenter.default.removeObserver(observer) }
        sessionObservers.removeAll()
        if Self.tapSink === self { Self.tapSink = nil }
        engine.stop()
        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
        converter = nil
    }
    /// Park the running phone capture for the next SETUP (8 s);
    /// expiry really stops it and releases the session.
    private func parkEngine() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver); self.configurationObserver = nil }
        for observer in sessionObservers { NotificationCenter.default.removeObserver(observer) }
        sessionObservers.removeAll()
        if Self.tapSink === self { Self.tapSink = nil }
        Self.discardParked()
        Self.parkedEngine = engine
        Self.parkedComboID = combo.id
        converter = nil
        let counted = activeCounted
        activeCounted = false
        let log = onLog
        let parked = engine
        let work = DispatchWorkItem {
            guard Self.parkedEngine === parked else { return }
            Self.discardParked()
            if counted { Self.changeActiveCaptures(-1) }
            log?("麦克风保持的采集引擎到期停止，释放会话")
            Self.scheduleSessionRestore(onLog: log)
        }
        Self.parkedExpiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
        onLog?("麦克风采集引擎保持运行 8 秒待下次 SETUP 复用（组合「\(combo.label)」）")
    }
    private static func discardParked() {
        parkedExpiry?.cancel(); parkedExpiry = nil
        if let parked = parkedEngine {
            parked.stop()
            parked.inputNode.removeTap(onBus: 0)
        }
        parkedEngine = nil; parkedComboID = -1
    }
    private func handleTapBuffer(_ buffer: AVAudioPCMBuffer) {
        guard state == .capturing else { tapDropped += 1; return }
        tapBuffers += 1
        if tapBuffers == 1 {
            let delayMs = Int((ProcessInfo.processInfo.systemUptime - comboStartedAt) * 1000)
            onLog?("麦克风 tap 首 buffer：组合开始后 \(delayMs) ms，格式 \(Self.describe(buffer.format))，帧长 \(buffer.frameLength)，引擎运行中=\(engine.isRunning)")
        }
        send(buffer)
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
            if converterOutFrames == 0 {
                onLog?("麦克风转换器首输出：\(output.frameLength) 帧（源帧长 \(input.frameLength)）")
            }
            converterOutFrames += Int(output.frameLength)
            for index in 0..<Int(output.frameLength) {
                let scaled = samples[index].isFinite ? max(-32768, min(32767, samples[index] * 32768)) : 0
                comboPeak = max(comboPeak, Int(abs(scaled)))
                let sample = UInt16(bitPattern: Int16(scaled))
                pending.append(UInt8(truncatingIfNeeded: sample >> 8)); pending.append(UInt8(truncatingIfNeeded: sample))
            }
            flushPending()
        } catch {
            failures += 1
            if failures <= 3 { onLog?(CWL("麦克风转换失败：{1}", [String(describing: error.localizedDescription)])) }
        }
    }
    func stop() { uplinkQueue.async { self.stopOnQueue() } }
    private func stopOnQueue() {
        guard state != .stopped else { return }
        let wasCapturing = state == .capturing
        // TEARDOWN before a level-verified hit counts as combo
        // failure (silent packets included): next SETUP tries
        // the next combo.
        if rotating, !hitMarked, deferredAdvance {
            onLog?("麦克风上行被拆（本轮启动失败已推进游标），下次 SETUP 试下一组合或从头再试")
        } else if rotating, !hitMarked, comboIndex + 1 < combos.count {
            Self.rotationLock.lock(); Self.rotationCursorID = combos[comboIndex + 1].id; Self.rotationLock.unlock()
            onLog?("麦克风上行被拆（组合「\(combo.label)」未命中：真实包 \(sentPackets - packetsAtComboStart)，峰值 \(comboPeak)/32768），下次 SETUP 试下一组合")
        } else if rotating, !hitMarked {
            Self.rotationLock.lock(); Self.rotationCursorID = nil; Self.rotationLock.unlock()
            onLog?("麦克风上行被拆（全部组合已试完未命中），下轮 SETUP 从头再试")
        }
        if carTriggerActive {
            Self.carMicTrigger?(carTriggerVariant, false)
            if carFrames == 0 { advanceCarTriggerVariant() }
            carTriggerActive = false
        }
        state = .stopped
        generation += 1
        watchdog?.cancel(); watchdog = nil
        silenceTimer?.cancel(); silenceTimer = nil
        // Keep a running phone capture alive across the
        // TEARDOWN->re-SETUP retry; car combo holds no engine.
        let park = wasCapturing && !combo.isCar && engine.isRunning
        if park { parkEngine() } else { teardownEngine() }
        connection.cancel(); pending.removeAll()
        markStep("已停止")
        if wasCapturing, !combo.isCar {
            if activeCounted { Self.changeActiveCaptures(-1); activeCounted = false }
            if sentPackets > 0 || Self.cycleLogDue() {
                onLog?("麦克风已停止（组合「\(combo.label)」），本轮喂回 \(sentPackets) 包（静音保活 \(silencePackets) 包，车机麦 \(carFrames) 帧）")
            }
            DispatchQueue.main.async { self.onState?(false, CWL("已停止")) }
            if !park { Self.scheduleSessionRestore(onLog: onLog) }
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

/// 1.10.0: in-app one-tap microphone auto test (user request).
/// Runs each combo locally for ~3 s — no WeChat / CarPlay uplink
/// SETUP needed — measuring packets (20 ms equivalents), peak
/// level and input route, then recommends the first passing
/// combo in canonical order. Car combo needs a connected head
/// unit (ch5 PCM via MicAutoTester.active); skipped otherwise.
final class MicAutoTester {
    struct Result {
        let combo: MicCombo
        let passed: Bool
        let packets: Int
        let peak: Int
        let route: String
        let reason: String
    }
    static weak var active: MicAutoTester?
    /// 1.10.2: same MODULE_STATUS trigger as live uplink.
    static var carMicTrigger: ((Int, Bool) -> Void)?
    var onUpdate: ((String) -> Void)?
    var onFinish: (([Result], MicCombo?) -> Void)?
    var onLog: ((String) -> Void)?
    private let queue = DispatchQueue(label: "TDSCarKit.micAutoTest", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var index = 0
    private var results: [Result] = []
    private var peak = 0
    private var frames = 0
    private var buffers = 0
    private var sampleRate = 48000
    private var generation = 0
    private var carConnected = false
    private let settings = MicSettings.load()

    func start(carConnected: Bool) {
        queue.async {
            self.generation += 1
            self.carConnected = carConnected
            self.index = 0
            self.results = []
            NativeMicrophone.discardParkedForTest()
            MicAutoTester.active = self
            self.onLog?("麦克风自动测试开始：逐组合各采集约 3 秒，请对着手机/车机说话")
            self.next(gen: self.generation)
        }
    }
    func cancel() {
        queue.async {
            self.generation += 1
            self.teardownEngine()
            MicAutoTester.active = nil
            self.restoreSession()
            self.emit("自动测试已取消")
        }
    }
    /// Head-unit mic PCM while the car combo is being tested.
    func feedCarPCM(_ data: Data) {
        queue.async {
            guard MicCombo.canonical.indices.contains(self.index),
                  MicCombo.canonical[self.index].isCar else { return }
            let channels = self.settings.effectiveCarChannels
            let frameBytes = channels * 2
            guard data.count >= frameBytes else { return }
            self.buffers += 1
            self.sampleRate = self.settings.effectiveCarRate
            data.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                for frame in 0..<(data.count / frameBytes) {
                    var sum = 0
                    for ch in 0..<channels {
                        let i = frame * frameBytes + ch * 2
                        sum += Int(Int16(bitPattern: UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8))
                    }
                    self.peak = max(self.peak, abs(sum / channels))
                    self.frames += 1
                }
            }
        }
    }
    private func emit(_ text: String) {
        DispatchQueue.main.async { self.onUpdate?(text) }
    }
    private func summaryText() -> String {
        results.map { r in
            "\(r.passed ? "通过" : "失败")「\(r.combo.label)」包 \(r.packets)，峰值 \(r.peak)/32768，路由 \(r.route)\(r.reason.isEmpty ? "" : "，\(r.reason)")"
        }.joined(separator: "\n")
    }
    private func next(gen: Int) {
        guard gen == generation else { return }
        guard index < MicCombo.canonical.count else { finish(); return }
        let combo = MicCombo.canonical[index]
        peak = 0; frames = 0; buffers = 0
        let prompt = combo.isCar ? "请对着车机说话" : "请对着手机说话"
        emit("\(summaryText())\(results.isEmpty ? "" : "\n")测试中（\(index + 1)/\(MicCombo.canonical.count)）「\(combo.label)」：\(prompt)，采集约 3 秒…")
        onLog?("麦克风自动测试组合「\(combo.label)」开始，\(prompt)")
        if combo.isCar {
            guard carConnected else {
                results.append(Result(combo: combo, passed: false, packets: 0, peak: 0,
                                      route: "-", reason: "未连接车机，跳过"))
                onLog?("麦克风自动测试组合「\(combo.label)」未连接车机，跳过")
                index += 1
                next(gen: gen)
                return
            }
            // 1.10.5: rotate trigger variants across tests via
            // the shared cursor (was fixed setting, variant0
            // retested forever, 16:21-16:22 log x3).
            let d = UserDefaults.standard
            let variant = min(4, max(0, d.object(forKey: "duylMicCarTriggerCursor") as? Int ?? self.settings.carTrigger))
            Self.carMicTrigger?(variant, true)
            self.onLog?("麦克风自动测试车机麦：已发 MODULE_STATUS 触发变体\(variant)「\(MicSettings.carTriggerLabels[variant])」，下次试变体\((variant + 1) % 8)")
            queue.asyncAfter(deadline: .now() + 3) {
                Self.carMicTrigger?(variant, false)
                if self.peak < 256 {
                    d.set((variant + 1) % 5, forKey: "duylMicCarTriggerCursor")
                }
                self.finishCombo(gen: gen, route: "CarLife ch5")
            }
            return
        }
        #if os(iOS)
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            guard let self else { return }
            self.queue.async {
                guard gen == self.generation else { return }
                guard granted else {
                    self.results.append(Result(combo: combo, passed: false, packets: 0, peak: 0,
                                               route: "-", reason: "麦克风权限被拒绝"))
                    self.index += 1
                    self.next(gen: gen)
                    return
                }
                self.beginPhoneCombo(combo, gen: gen)
            }
        }
        #else
        results.append(Result(combo: combo, passed: false, packets: 0, peak: 0, route: "-", reason: "需要 iPhone/iPad"))
        index += 1
        next(gen: gen)
        #endif
    }
    private func beginPhoneCombo(_ combo: MicCombo, gen: Int) {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try NativeMicrophone.activateCaptureSession(label: combo.label, voiceChat: combo.voiceChat,
                                                        mixWithOthers: settings.mixWithOthers,
                                                        defaultToSpeaker: false,
                                                        builtInInput: combo.builtInInput, log: onLog)
            let route = session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
            if NativeMicrophone.routeIsSelfLoopInvalid(label: combo.label, log: onLog) {
                results.append(Result(combo: combo, passed: false, packets: 0, peak: 0,
                                      route: route, reason: "输入路由 CarAudio 自环且无内置麦克风可用判无效"))
                index += 1
                next(gen: gen)
                return
            }
            let engine = AVAudioEngine()
            self.engine = engine
            if combo.voiceProcessing, #available(iOS 13.0, *) {
                try? engine.inputNode.setVoiceProcessingEnabled(true)
            }
            let input = engine.inputNode
            _ = engine.mainMixerNode
            var format = input.outputFormat(forBus: 0)
            for _ in 1...5 where format.sampleRate <= 0 || format.channelCount == 0 {
                Thread.sleep(forTimeInterval: 0.1)
                format = input.outputFormat(forBus: 0)
            }
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw ProtocolError.malformed(CWL("麦克风输入格式无效 \(NativeMicrophone.describeForTest(format))"))
            }
            sampleRate = Int(format.sampleRate)
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
                guard let self else { return }
                var localPeak = 0
                if let channel = buffer.floatChannelData?[0] {
                    for i in 0..<Int(buffer.frameLength) {
                        let v = channel[i].isFinite ? abs(channel[i]) : 0
                        localPeak = max(localPeak, Int(min(1, v) * 32768))
                    }
                }
                let count = Int(buffer.frameLength)
                self.queue.async {
                    guard gen == self.generation else { return }
                    self.buffers += 1
                    self.frames += count
                    self.peak = max(self.peak, localPeak)
                }
            }
            engine.prepare()
            try engine.start()
            queue.asyncAfter(deadline: .now() + 3) { self.finishCombo(gen: gen, route: route) }
        } catch {
            teardownEngine()
            if NativeMicrophone.isCannotInterruptOthers(error) {
                // Occupied by another app's recording (WeChat):
                // every remaining phone combo would fail the
                // same way; say so plainly and stop the test.
                let reason = "其他应用占用（cannotInterruptOthers），先关微信录音再测"
                onLog?("麦克风自动测试中止：\(reason)")
                emit("\(summaryText())\(results.isEmpty ? "" : "\n")\(reason)")
                results.append(Result(combo: combo, passed: false, packets: 0, peak: 0,
                                      route: "-", reason: reason))
                index = MicCombo.canonical.count
                finish()
                return
            }
            results.append(Result(combo: combo, passed: false, packets: 0, peak: 0,
                                  route: "-", reason: "采集启动失败：\(error.localizedDescription)"))
            index += 1
            next(gen: gen)
        }
        #endif
    }
    private func finishCombo(gen: Int, route: String) {
        guard gen == generation else { return }
        teardownEngine()
        let combo = MicCombo.canonical[index]
        let packets = sampleRate > 0 ? frames * 50 / sampleRate : 0
        let passed = packets >= 25 && peak >= 256
        let reason = passed ? "" : (packets < 25 ? "真实包不足（tap buffer \(buffers)）" : "只有静音（峰值低于 256）")
        results.append(Result(combo: combo, passed: passed, packets: packets, peak: peak, route: route, reason: reason))
        onLog?("麦克风自动测试组合「\(combo.label)」\(passed ? "通过" : "失败")：包 \(packets)，峰值 \(peak)/32768，路由 \(route)\(reason.isEmpty ? "" : "，\(reason)")")
        index += 1
        next(gen: gen)
    }
    private func teardownEngine() {
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
    }
    private func restoreSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if session.category == .playAndRecord {
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }
    private func finish() {
        MicAutoTester.active = nil
        restoreSession()
        let recommended = results.first(where: { $0.passed })?.combo
        emit("\(summaryText())\n\(recommended.map { "推荐组合：「\($0.label)」，可一键设为上次成功/默认" } ?? "全部组合未通过：请确认已对着麦克风说话、权限已开，日志已记录每组合原因")")
        onLog?("麦克风自动测试完成：\(recommended.map { "推荐组合「\($0.label)」" } ?? "全部未通过")")
        let done = results
        DispatchQueue.main.async { self.onFinish?(done, recommended) }
    }
}
