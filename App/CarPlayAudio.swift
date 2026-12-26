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
    /// 1.10.18 音量记忆：车机有线音量 0–1，设置滑杆写入、启动恢复。
    static var wiredVolume: Float = Float(min(1, max(0,
        UserDefaults.standard.object(forKey: "duylWiredVolume") as? Double ?? 1)))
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
    private var lastCallPCM: TimeInterval?
    var hasRecentCallPCM: Bool {
        feedbackLock.lock(); defer { feedbackLock.unlock() }
        guard let lastCallPCM else { return false }
        return ProcessInfo.processInfo.systemUptime - lastCallPCM < 6
    }
    private var renderedSampleTime: UInt32?
    private var browserClock: (rtp: UInt32, host: UInt64)?
    private static let renderQueue = DispatchQueue(label: "TDSCarKit.audio", qos: .userInteractive)
    // Audio decoding never blocks the video/RTSP queue. All streams share this queue.
    private static var playingStreams = 0
    /// 1.10.25: keep-alive may play-only revive only when no
    /// CarPlay audio stream is playing (avoid disturbing a
    /// live stream's session; 1.10.23 play killed event
    /// channel within ~1s while active).
    private static let playingLock = NSLock()
    static var hasPlayingStream: Bool {
        playingLock.lock(); defer { playingLock.unlock() }
        return playingStreams > 0
    }
    /// QC: atomic check+play for keep-alive play-only;
    /// holds playingLock across body so a stream cannot
    /// register between the idle check and player.play().
    static func performIfIdleAudio(_ body: () -> Bool) -> Bool? {
        playingLock.lock(); defer { playingLock.unlock() }
        guard playingStreams == 0 else { return nil }
        return body()
    }
    fileprivate static func adjustPlayingStreams(_ delta: Int) {
        playingLock.lock(); playingStreams += delta; playingLock.unlock()
    }
    /// 1.10.25: returning to car / new session: clear stale
    /// prompt duck so media is not stuck at 30% (reported
    /// no/low sound after leaving and returning).
    static func resetDuckForNewSession() {
        // Serialized with forwardPCM on renderQueue (QC).
        renderQueue.async { promptDuckUntil = 0; duckLogged = false; telephonyDuckCount = 0; telephonyDuckGeneration += 1 }
    }
    // 1.10.18 ducking (OpenXPlay default): prompt/navigation
    // PCM ducks music PCM to 30% while prompt is active.
    // All streams share renderQueue, so no lock needed.
    private static var promptDuckUntil = 0.0
    private static var duckLogged = false
    // GPT质检: 方案2 PCMMusicDuck按通话状态全程duck,
    // 不靠telephony PCM逐帧刷新0.3s窗口(静默>0.3s音乐
    // 恢复、挂断残留0.3s, 与规格不等价)。renderQueue串行。
    private static var telephonyDuckCount = 0  // 仅renderQueue访问
    private static var telephonyDuckGeneration = 0
    private var duckCounted = false
    private var duckGeneration = -1
    #if os(iOS)
    private static var hasSpeakerOverride = false
    #endif
    var onLog: ((String) -> Void)?
    private let stream: CarLifeAudioStream
    private let onAudio: ((CarLifeAudioEvent) -> Void)?
    private let audioRoute: Int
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
    private var wiredLogged = false
    private var callPCMPeak = 0
    init(secret: SymmetricKey, peerAddress: String, connectionID: UInt64, format: ReceiverAudioFormat,
         microphonePort: UInt16? = nil, type: Int, audioType: String, onAudio: ((CarLifeAudioEvent) -> Void)?, wired: Bool = false) throws {
        self.audioType = audioType
        let settings = UserDefaults.standard
        let plan = settings.object(forKey: "duylCallPlan") as? Int ?? 2
        let meter = type == 100 && audioType == "telephony" && microphonePort != nil ? CallUplinkMeter() : nil
        let stream = CarLifeAudioStream(type: type, audioType: audioType, rate: format.sampleRate,
                                        channels: format.channels, plan: plan,
                                        overrideChannel: settings.integer(forKey: "duylCallDownlinkChannel"), uplink: meter, wired: wired)
        self.stream = stream
        // 建流时固定出口；本机预览没有 CarLife 接收端，仍由 AVAudioEngine 播放。
        let audioRoute = settings.integer(forKey: "duylAudioRoute")
        self.audioRoute = audioRoute
        self.onAudio = (audioRoute == 0 || audioRoute == 3) ? onAudio : nil
        self.queue = Self.renderQueue; self.connectionID = connectionID; self.format = format
        decoder = try NativeAudioDecoder(format: format)
        output = decoder.output
        cipher = AudioStream(secret: secret, connectionID: connectionID)
        data = try AudioDatagramPort(queue: Self.renderQueue, peerAddress: peerAddress)
        control = try AudioDatagramPort(queue: Self.renderQueue, peerAddress: peerAddress)
        dataPort = data.port; controlPort = control.port
        if let microphonePort, !format.isAAC, format.channels == 1 {
            let mic = NativeMicrophone(secret: secret, connectionID: connectionID, address: peerAddress, port: microphonePort, format: format, audioType: audioType)
            mic.callMeter = meter
            mic.speechGrace = stream.speechGrace(wired: wired && self.onAudio != nil, plan: plan, source: mic.settings.source)
            microphone = mic
        }
        // 开始、音频包和结束均经同一串行队列，旧流的结束先于替代流开始。
        if let tap = self.onAudio { queue.async { tap(.started(stream)) } }
        if stream.role == .telephony, plan == 2 {
            duckCounted = true
            Self.renderQueue.async { [weak self] in
                guard let self else { return }
                self.duckGeneration = Self.telephonyDuckGeneration
                Self.telephonyDuckCount += 1
            }
        }
        data.onPacket = { [weak self] in self?.receive($0) }
    }
    private func receive(_ wire: Data) {
        guard active else { return }
        var claimedThisPacket = false
        do {
            let packet = try cipher.receive(wire)
            // Decode every accepted compressed packet to preserve the codec's overlap state.
            packets += 1
            if packets == 1 { microphone?.noteDownlinkPacket() }
            if let lastTimestamp, Int32(bitPattern: packet.timestamp &- lastTimestamp) <= 0 { latePackets += 1; return }
            lastTimestamp = packet.timestamp
            guard let buffer = try decoder.decode(packet.samples) else { return }
            if onAudio != nil {
                if !wiredLogged {
                    wiredLogged = true
                    onLog?("[音频] \(audioType) → \(stream.role.rawValue) ch\(stream.lane.rawValue) PCM \(stream.rate)Hz/\(stream.channels)声道")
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
                // QC: claim idle-audio slot BEFORE session
                // config/engine start so keep-alive play-only
                // cannot overlap stream startup; revoked in
                // catch below, retained until stop otherwise.
                playing = true; Self.adjustPlayingStreams(1); claimedThisPacket = true
                #if os(iOS)
                let session = AVAudioSession.sharedInstance()
                // DuylCarPlay 声音出口：0 自动 / 1 车机蓝牙 / 2 iPhone 扬声器 / 3 MyLife（有线，PCM 转发车机）；自动+CarLife 输出同样走有线
                let needsDuplexCategory = microphone != nil || Self.hasSpeakerOverride || self.audioRoute == 2
                var options: AVAudioSession.CategoryOptions = (Self.hasSpeakerOverride || self.audioRoute == 2) ? [.defaultToSpeaker] : []
                if self.audioRoute != 2 { options.insert(.allowBluetoothA2DP) }
                // 1.9.6: never interrupt the app that asked for
                // speech (WeChat voice occupied) — mix always when
                // a microphone uplink exists or keep-alive holds.
                if BackgroundKeepAlive.holdsAudioSession || microphone != nil { options.insert(.mixWithOthers) }
                let category: AVAudioSession.Category = needsDuplexCategory ? .playAndRecord : .playback
                if session.category != category || session.mode != .default || session.categoryOptions != options {
                    try session.setCategory(category, mode: .default, options: options)
                }
        try session.setActive(true)
                if self.audioRoute == 2 {
                    if session.category != .playAndRecord {
                        try session.setCategory(.playAndRecord, mode: .default, options: options.union(.defaultToSpeaker))
                    }
                    try session.overrideOutputAudioPort(.speaker)
                    Self.hasSpeakerOverride = true
                    onLog?(CWL("声音出口：iPhone 扬声器"))
                } else if self.audioRoute == 1 {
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
            if claimedThisPacket {
                playing = false; Self.adjustPlayingStreams(-1)
                #if os(iOS)
                Self.deactivateSessionIfIdle()
                #endif
            }
            rejected += 1
            if rejected <= 3 { onLog?(CWL("音频数据包被拒绝：{1}", [String(describing: error.localizedDescription)])) }
        }
    }

    /// 按建流时选定的格式转 s16le。分包由车机输出端完成，不缓存或丢弃尾帧。
    private func forwardPCM(_ buffer: AVAudioPCMBuffer) {
        guard let planes = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let inFrames = Int(buffer.frameLength)
        let inRate = format.sampleRate
        let outFrames = max(1, inFrames * stream.rate / max(1, inRate))
        let callPCM = stream.role == .telephony || stream.role == .voice || audioType == "default"
        let nowDuck = ProcessInfo.processInfo.systemUptime
        let ducking = stream.role == .media && (nowDuck < Self.promptDuckUntil || Self.telephonyDuckCount > 0)
        if ducking, !Self.duckLogged {
            Self.duckLogged = true
            onLog?("通话或提示音期间音乐压到 30%")
        } else if stream.role == .media, !ducking {
            Self.duckLogged = false
        }
        // 通话下行不受音乐滑杆影响；增益 1.0，不额外放大。
        let gain: Float = (audioType == "telephony" ? 1.0 : Self.wiredVolume) * (ducking ? 0.3 : 1.0)
        var packetPeak = 0
        var chunk = Data(capacity: outFrames * stream.channels * 2)
        for frame in 0..<outFrames {
            let src = min(inFrames - 1, frame * inRate / stream.rate)
            for channel in 0..<stream.channels {
                let plane = planes[min(channel, format.channels - 1)]
                var value = plane[src].isFinite ? plane[src] : 0
                value = max(-1, min(1, value)) * gain
                let signed = Int16((value.isFinite ? max(-1, min(1, value)) : 0) * 32767)
                if stream.role != .media { packetPeak = max(packetPeak, abs(Int(signed))) }
                let sample = UInt16(bitPattern: signed)
                chunk.append(UInt8(truncatingIfNeeded: sample))
                chunk.append(UInt8(truncatingIfNeeded: sample >> 8))
            }
        }
        if stream.role == .alert, packetPeak > 32 { Self.promptDuckUntil = nowDuck + 0.3 }
        if stream.role == .telephony {
            feedbackLock.lock(); lastCallPCM = ProcessInfo.processInfo.systemUptime; feedbackLock.unlock()
        }
        onAudio?(.pcm(stream, chunk, peak: packetPeak))
        if callPCM {
            callPCMPeak = max(callPCMPeak, packetPeak)
            if nowDuck >= nextStatistics {
                let target = stream.uplink?.testing == true ? "自动检测（以分组记录为准）" : "ch\(stream.lane.rawValue)"
                onLog?("[CALL-RX] \(audioType) PCM 目标 \(target)，累计数据包=\(packets)，窗口峰值=\(callPCMPeak)/32768")
                nextStatistics = nowDuck + 5
                callPCMPeak = 0
            }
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
        onAudio?(.ended(stream))
        if duckCounted { duckCounted = false; if duckGeneration == Self.telephonyDuckGeneration { Self.telephonyDuckCount = max(0, Self.telephonyDuckCount - 1) } }
        microphone?.stop(); microphone = nil // 1.9.7: stop is queue-serialized
        data.stop(); control.stop(); player?.stop(); engine?.stop(); queuedFrames = 0
        if playing {
            playing = false; Self.adjustPlayingStreams(-1)
            #if os(iOS)
            Self.deactivateSessionIfIdle()
            #endif
        }
    }
    #if os(iOS)
    /// Releases the shared session after the last stream, unless the background keep-alive still
    /// plays in it: deactivating would stop that player too and iOS would suspend the app.
    static func deactivateSessionIfIdle(releaseSpeakerOverride: Bool = false) {
        guard playingStreams == 0 else { return }
        let session = AVAudioSession.sharedInstance()
        if hasSpeakerOverride {
            guard releaseSpeakerOverride else { return }
            hasSpeakerOverride = false
            // QC: override/setCategory + deactivate all
            // inside holding lock; if keep-alive started
            // meanwhile, keep mixWithOthers and stay active.
            var deactivated = false
            BackgroundKeepAlive.performIfNotHolding {
                try? session.overrideOutputAudioPort(.none)
                try? session.setCategory(.playback, mode: .default, options: [])
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                deactivated = true
            }
            if !deactivated {
                try? session.overrideOutputAudioPort(.none)
                try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            return
        }
        BackgroundKeepAlive.performIfNotHolding {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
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
    static func load() -> MicSettings {
        let d = UserDefaults.standard
        func int(_ key: String, _ fallback: Int) -> Int { d.object(forKey: key) as? Int ?? fallback }
        func bool(_ key: String, _ fallback: Bool) -> Bool { d.object(forKey: key) as? Bool ?? fallback }
        return MicSettings(source: int("duylMicSource", 0), autoTest: bool("duylMicAutoTest", true),
                           sessionMode: int("duylMicSessionMode", 0), input: int("duylMicInput", 0),
                           mixWithOthers: bool("duylMicMix", true), silenceKeepalive: bool("duylMicSilence", true),
                           carRate: int("duylMicCarRate", 0), carChannels: int("duylMicCarChannels", 0),
                           encoding: int("duylMicEncoding", 0))
    }
    var sourceLabel: String { ["自动", "车机麦克风", "手机麦克风"][min(2, max(0, source))] }
    // 1.10.8: variant = rate x channels, persisted once a
    // car-mic hit proves the format (嬴政); explicit setting wins.
    var effectiveCarRate: Int {
        if carRate != 0 { return carRate }
        let detected = UserDefaults.standard.object(forKey: "duylMicCarDetectedRate") as? Int ?? 0
        return detected > 0 ? detected : 16000
    }
    var effectiveCarChannels: Int {
        if carChannels != 0 { return carChannels }
        let detected = UserDefaults.standard.object(forKey: "duylMicCarDetectedChannels") as? Int ?? 0
        return detected > 0 ? detected : 1
    }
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
    /// Ordered combos for one uplink. 1.10.17 (Gemini): voice
    /// and call cursors/last-good are isolated — telephony used
    /// to inherit the voice rotation cursor (phone voiceChat)
    /// and bypass the car mic + call dual frames entirely.
    /// Call: car mic only, no phone fallback (WeChat VoIP holds
    /// the record session; phone combos feed 0 packets).
    /// Voice: car(B) -> phone voiceChat+built-in (default+built-in
    /// dropped per Gemini: torn down while WeChat records).
    static func ordered(settings: MicSettings, isCall: Bool) -> (combos: [MicCombo], rotating: Bool) {
        if isCall {
            // 1.10.38 redo: no phone-mic fallback (user order);
            // both plans car mic only, OpenXPlay alignment is
            // in the module table / open sequence.
            return ([canonical[0]], false)
        }
        switch settings.source {
        case 1: return ([canonical[0]], false)
        case 2: return ([canonical[2]], false)
        default:
            let defaults = UserDefaults.standard
            // Migrate old shared last-good into the voice key once.
            if defaults.object(forKey: "duylMicLastGoodVoice") == nil,
               let old = defaults.object(forKey: "duylMicLastGood") as? Int, old == 0 || old == 2 {
                defaults.set(old, forKey: "duylMicLastGoodVoice")
            }
            let voice = [canonical[0], canonical[2]]
            let lastGood = defaults.object(forKey: "duylMicLastGoodVoice") as? Int
            var list = voice
            if let lastGood, let hit = voice.first(where: { $0.id == lastGood }) {
                list = [hit] + voice.filter { $0.id != lastGood }
            }
            return (list, true)
        }
    }
}

/// On-demand mono PCM/Opus capture for a negotiated voice uplink. All state is main-thread.
/// Music streams never request microphone permission or activate recording.
final class NativeMicrophone {
    var callMeter: CallUplinkMeter?
    // 仅手机采集在自己的队列创建引擎，车机麦 SETUP 不进入 AVAudioEngine。
    private var engine: AVAudioEngine!
    var speechGrace: TimeInterval = 0
    private var waitingForCallClose = false
    private let packetizer: MicrophonePacketizer
    private let connection: NWConnection
    private let rate: Int
    private let format: ReceiverAudioFormat
    private let audioType: String
    private var isCall: Bool { audioType == "telephony" }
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
    // 1.10.21 video-call silence: cross-instance uplink owner.
    // A speech phone combo blocked in cannotInterrupt retries /
    // route waits outlived its TEARDOWN and kept mutating the
    // shared AVAudioSession after telephony SETUP replaced it;
    // ch5 stopped after ~11 silent frames and never recovered.
    // Each SETUP claims ownership synchronously; superseded
    // instances may only clean up themselves.
    private let ownerID = UUID()
    private static var currentOwnerID: UUID?
    // SETUP / TEARDOWN 只持有短锁。手机录音的系统调用单独串行，期间允许新车机麦接管。
    private static let ownerLock = NSRecursiveLock()
    private static let sessionLock = NSRecursiveLock()
    private var isCurrentOwner: Bool {
        Self.ownerLock.lock(); defer { Self.ownerLock.unlock() }
        return Self.currentOwnerID == ownerID
    }
    private var invalidated = false // guarded by ownerLock (arbitration)
    /// Session-mutation gate: current owner and not stopped.
    /// stop() invalidates synchronously so a blocked retry
    /// wakes to a closed gate even without a newer SETUP.
    private var canMutateSession: Bool {
        Self.ownerLock.lock(); defer { Self.ownerLock.unlock() }
        return !invalidated && Self.currentOwnerID == ownerID
    }
    private func claimOwnership() {
        Self.ownerLock.lock(); Self.currentOwnerID = ownerID; Self.ownerLock.unlock()
    }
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
    private var leadPaddingRemaining = 0
    private var lastRealPacketAt = 0.0
    private static var lastCycleLogAt = 0.0
    private static var pendingSessionRestore: DispatchWorkItem?
    // 1.9.9: source/combo rotation. Cursor survives TEARDOWN so
    // the next SETUP tries the next combo when this uplink died
    // before a hit; reset on hit.
    fileprivate let settings = MicSettings.load()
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
    private var lastCarFrameAt = 0.0
    private var carOpenedAt = 0.0
    private var carSuspectLogged = false
    private var carRecoveryDone = false
    private var carBytes = 0
    private var carPeak = 0
    private var carLoggedAt = 0.0
    private var droppedWithoutRequest = 0
    // 1.10.0: hit requires audible level, not packet count alone
    // (1.9.9 false hit: CarAudio loop fed 2500 silent packets).
    private var comboPeak = 0
    private var windowPeak = 0
    private var windowStartedAt = 0.0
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
    private static var parkedLease = 0
    private static var parkedCounted = false // active-count responsibility held by slot
    private static var parkedExpiry: DispatchWorkItem?
    private static let tapSlots = DispatchSemaphore(value: 4)
    // 1.10.3: cursor by combo id, nil = start at combos[0]
    // (last-good first). The old index cursor overrode the
    // last-good ordering, so every round re-paid failed combos.
    private static var rotationCursorVoiceID: Int?
    private static var rotationCursorCallID: Int?
    private var cursorID: Int? {
        get { isCall ? Self.rotationCursorCallID : Self.rotationCursorVoiceID }
        set { if isCall { Self.rotationCursorCallID = newValue } else { Self.rotationCursorVoiceID = newValue } }
    }
    /// 1.10.17 probe switch: 0 = 800 ms (1.10.3 proven,
    /// default), 1 = 1400 ms (Gemini: head-unit lane needs
    /// 1.0-1.2 s; conflicts with 1.10.3, manual A/B test).
    private var carProbeMs: Int {
        // 有线方案 2 的 B 组切换后，实车约 1.55–1.59 秒才记录到车机麦回传。
        // 仅给自动选麦的 24k 前导语音留足等待时间，避免提前启动手机麦。
        if speechGrace > 0 { return 2_000 }
        return UserDefaults.standard.object(forKey: "duylCarProbe") as? Int == 1 ? 1400 : 800
    }
    /// 1.10.17 call timing switch (assistant disagreement,
    /// settled: 嬴政 correct, 商鞅 conceded):
    /// 1 = defer open until first downlink packet (default),
    /// 0 = open at SETUP immediately (manual test only).
    private var callTimingDeferred: Bool {
        // 1.10.24: telephony opens at SETUP immediately by
        // default (outgoing ringback: deferring to first
        // downlink left ch5 at 0 frames, 2026-12-20 log;
        // OpenXPlay phoneCallState is independent). Manual
        // duylCallTiming=1 restores deferred for A/B.
        isCall && (UserDefaults.standard.object(forKey: "duylCallTiming") as? Int == 1)
    }
    private var carOpenDeferred = false
    /// Car mic confirmed silent this app session: probe
    /// once (800 ms), then skip the wait on later rounds.
    private static var carMicConfirmedSilent = false
    private static var carMicSilentHintLogged = false
    /// 1.10.8: set by NativeReceiver; ch1 65572 open /
    /// 65571 close around the uplink window (三方定版).
    static var carMicOpen: ((Bool, Bool, Bool) -> Void)?  // (open, isCall, preserveCallState)
    static var carMicFallback: ((CallUplinkMeter?) -> Void)?
    private var carMicIsOpen = false
    private var carMicResent = false
    private var carRecoveryCompletedAt: TimeInterval?
    private var carLegacyFallbackRequested = false
    // 1.10.16 telephony fix: the iPhone tore the telephony
    // uplink down ~40 ms after SETUP (real-car log 22:17:51,
    // Opus 48k, 0 real packets) while speechRecognition 24k
    // hit at peak 4383. Closing the car mic on every TEARDOWN
    // forces the head unit to restart the ch5 lane each retry
    // and it never gets streaming inside 40 ms. Hold the lane
    // open 2 s past TEARDOWN; a re-SETUP inside the window
    // reuses it without resending 65572.
    private static var carMicHeldOpen = false
    private static var carMicHeldIsCall = false
    private static var carMicCallPending = false
    private static var carMicHeldOwnerID: UUID?
    private static var carMicHeldMeter: CallUplinkMeter?
    private static var carMicLastFrameAt = 0.0
    private static var carMicPendingClose: DispatchWorkItem?
    private static var carMicLease = 0
    private static var carMicRecovering = false
    private static var speechProbeSuppressUntil = 0.0 // 1.10.26 post-call probe
    private static let carMicHoldLock = NSLock()
    /// Claim the car-mic lane. Returns true when an already
    /// open lane is reused (no 65572 resend needed).
    private static func claimCarMicLane(isCall: Bool, ownerID: UUID, meter: CallUplinkMeter?, isValid: () -> Bool) -> Bool? {
        carMicHoldLock.lock(); defer { carMicHoldLock.unlock() }
        ownerLock.lock(); defer { ownerLock.unlock() } // held across lane update+open: owner transfer cannot interleave
        guard isValid(), currentOwnerID == ownerID else { return nil } // superseded/stopped: explicit failure
        // 1.10.26 (GPT gpt-6.2-astra): post-call speech probe
        // must not reopen VR/car mic (dash mic-input + route
        // stuck on phone speaker). Silence uplink only.
        if !isCall, ProcessInfo.processInfo.systemUptime < speechProbeSuppressUntil {
            return true
        }
        carMicPendingClose?.cancel(); carMicPendingClose = nil
        // 1.10.21: reuse only a healthy lane held for the same
        // role; owner/role change or ch5 stale >0.5s reopens
        // (65572 + call dual frames) instead of blind reuse.
        let stale = ProcessInfo.processInfo.systemUptime - carMicLastFrameAt > 0.5
        let reused = carMicHeldOpen && carMicHeldIsCall == isCall && !stale && !carMicRecovering
            && carMicHeldMeter?.needsFreshOpen != true
        carMicHeldMeter = meter
        carMicLease += 1
        carMicRecovering = false
        carMicHeldOpen = true; carMicHeldIsCall = isCall; carMicHeldOwnerID = ownerID
        if isCall { carMicCallPending = true }
        if !reused { carMicOpen?(true, isCall, false) } // open inside lane lock, bound to this lease
        return reused
    }
    /// TEARDOWN: keep the lane open 2 s for the re-SETUP.
    private static func releaseCarMicLaneDelayed(ownerID: UUID, onLog: ((String) -> Void)?) {
        carMicHoldLock.lock()
        guard carMicHeldOwnerID == ownerID else { carMicHoldLock.unlock(); return }
        carMicPendingClose?.cancel()
        let lease = carMicLease
        let work = DispatchWorkItem {
            carMicHoldLock.lock()
            guard carMicHeldOwnerID == ownerID, carMicLease == lease else { carMicHoldLock.unlock(); return }
            carMicHeldOpen = false; carMicPendingClose = nil; carMicHeldOwnerID = nil
            let wasCall = carMicHeldIsCall || carMicCallPending; carMicHeldIsCall = false; carMicCallPending = false
            if wasCall { speechProbeSuppressUntil = ProcessInfo.processInfo.systemUptime + 6 }
            // Close inside the lock: claim/open cannot interleave
            // between the owner check and the close frame.
            carMicOpen?(false, wasCall, false)
            carMicHoldLock.unlock()
            // 通话压低随对应下行流结束而释放；旧麦克风延迟关闭不得清空新通话计数。
            if wasCall { CarPlayAudio.endMediaSession() }
            onLog?("车机麦保持开麦 2 秒到期，已发关麦 65571")
        }
        carMicPendingClose = work
        carMicHoldLock.unlock()
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 2.0, execute: work)
        onLog?("车机麦 TEARDOWN 后保持开麦 2 秒，重 SETUP 复用不重开")
    }
    /// Bounded recovery: mark lane recovering (not reusable)
    /// and close atomically under the lane lock.
    private static func beginCarMicRecovery(ownerID: UUID, isCall: Bool, isValid: () -> Bool) -> Int? {
        carMicHoldLock.lock(); defer { carMicHoldLock.unlock() }
        ownerLock.lock(); defer { ownerLock.unlock() }
        guard isValid(), currentOwnerID == ownerID, carMicHeldOwnerID == ownerID else { return nil }
        carMicRecovering = true
        carMicOpen?(false, isCall, true)
        return carMicLease
    }
    private static func endCarMicRecovery(ownerID: UUID, lease: Int, isCall: Bool, isValid: () -> Bool) -> Bool {
        carMicHoldLock.lock(); defer { carMicHoldLock.unlock() }
        ownerLock.lock(); defer { ownerLock.unlock() }
        guard isValid(), currentOwnerID == ownerID, carMicHeldOwnerID == ownerID,
              carMicRecovering, carMicLease == lease else { return false }
        carMicRecovering = false
        carMicOpen?(true, isCall, true)
        return true
    }
    /// Combo switch / silent: close now, drop the hold.
    private static func closeCarMicLaneNow(ownerID: UUID) {
        carMicHoldLock.lock()
        guard carMicHeldOwnerID == nil || carMicHeldOwnerID == ownerID else { carMicHoldLock.unlock(); return }
        carMicPendingClose?.cancel(); carMicPendingClose = nil
        carMicHeldOpen = false; carMicHeldOwnerID = nil; carMicRecovering = false
        let wasCall = carMicHeldIsCall || carMicCallPending; carMicHeldIsCall = false; carMicCallPending = false
        if wasCall { speechProbeSuppressUntil = ProcessInfo.processInfo.systemUptime + 6 }
        carMicOpen?(false, wasCall, false) // inside lock, see delayed close
        carMicHoldLock.unlock()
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
    init(secret: SymmetricKey, connectionID: UInt64, address: String, port: UInt16, format: ReceiverAudioFormat, audioType: String = "") {
        self.rate = format.sampleRate; self.format = format; self.audioType = audioType
        packetizer = MicrophonePacketizer(secret: secret, connectionID: connectionID)
        connection = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port(rawValue: 9)!, using: .udp)
    }
    private var startClaimed = false
    func start() {
        // Lifecycle gate + ownership claim as one protected
        // step: repeat start / start-after-stop must not steal
        // ownership from the live uplink.
        Self.ownerLock.lock()
        guard !startClaimed, !invalidated else { Self.ownerLock.unlock(); return }
        startClaimed = true
        claimOwnership() // inside arbitration lock: stop cannot interleave
        Self.ownerLock.unlock()
        uplinkQueue.async { self.startOnQueue() }
    }
    private func startOnQueue() {
        guard state == .idle else {
            onLog?("麦克风启动忽略：状态非 idle（防重入）")
            return
        }
        guard canMutateSession else { state = .stopped; return }
        state = .starting
        generation += 1
        let gen = generation
        let ordered = MicCombo.ordered(settings: settings, isCall: isCall)
        combos = ordered.combos; rotating = ordered.rotating
        deferredAdvance = false
        Self.rotationLock.lock()
        comboIndex = rotating ? (combos.firstIndex { $0.id == cursorID } ?? 0) : 0
        Self.rotationLock.unlock()
        if speechGrace > 0 {
            Self.carMicHoldLock.lock()
            waitingForCallClose = Self.carMicCallPending
            let recentlyClosed = ProcessInfo.processInfo.systemUptime < Self.speechProbeSuppressUntil
            Self.carMicHoldLock.unlock()
            if !waitingForCallClose && (recentlyClosed || combos.first?.isCar == false) {
                // 电话已关麦后的新语音消息、已验证过手机麦的设备，保留原来的选麦顺序。
                speechGrace = 0
            } else {
                // 短探针不使用上次的失败游标。
                combos = [MicCombo.canonical[0], MicCombo.canonical[2]]
                comboIndex = 0
                onLog?("[SPEECH-CH5] 24k 低电平保护 \(speechGrace)s，等待电话关麦=\(waitingForCallClose)")
            }
        }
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
        comboPeak = 0; windowPeak = 0; windowStartedAt = ProcessInfo.processInfo.systemUptime; tapBuffers = 0; tapDropped = 0; converterOutFrames = 0
        carRecoveryCompletedAt = nil; carLegacyFallbackRequested = false
        markStep("组合开始（\(combo.label)）")
        onLog?("麦克风组合开始：「\(combo.label)」（\(comboIndex + 1)/\(combos.count)）")
        DispatchQueue.main.async { self.onState?(false, "组合「\(self.combo.label)」测试中") }
        if combo.isCar {
            state = .capturing
            markStep("车机麦等待 ch5 数据")
            carMicResent = false
            if waitingForCallClose { return } // 不抢占延迟关麦，也不触发手机麦兜底
            if callTimingDeferred {
                // 嬴政: telephony open deferred to first downlink.
                carOpenDeferred = true
                carMicIsOpen = false
                onLog?("[CALL-TX] SETUP立即静音保活采集，双帧延后首下行包只发一次（状态锁存），等首个下行包再发双帧+65572")
            } else {
                openCarMicNow()
            }
            onLog?("\(isCall ? "[CALL-TX]" : "[SPEECH-CH5]") 车机麦克风：等待 CarLife ch5 PCM（假定 s16le \(settings.effectiveCarRate)Hz \(settings.effectiveCarChannels)声道），无帧探测 \(carProbeMs)ms\(isCall ? "（通话禁手机回退）" : "")")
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
    private func openCarMicNow() {
        carOpenDeferred = false
        carMicIsOpen = true
        carOpenedAt = ProcessInfo.processInfo.systemUptime
        guard let reusedLane = Self.claimCarMicLane(isCall: isCall, ownerID: ownerID, meter: callMeter, isValid: { canMutateSession }) else {
            onLog?("[GEN-CHK] 开麦被取代/已停止，终止车机麦启动")
            carMicIsOpen = false
            return
        }
        if reusedLane {
            onLog?("\(isCall ? "[CALL-TX]" : "[SPEECH-CH5]") 车机麦克风：复用保持开麦的 ch5 通道，不重发 65572")
        }
    }
    /// First downlink packet (嬴政 call timing): open now.
    func noteDownlinkPacket() {
        uplinkQueue.async { [weak self] in
            guard let self, self.carOpenDeferred, self.state == .capturing else { return }
            self.onLog?("[CALL-TX] 首个下行包到达，延后开麦：发双帧+65572")
            self.comboStartedAt = ProcessInfo.processInfo.systemUptime
            self.openCarMicNow()
        }
    }
    /// 20 ms silent frames until real capture packets flow (and
    /// whenever capture stalls >40 ms), so the phone always sees
    /// a live uplink from SETUP onward. Runs on uplinkQueue,
    /// serial with send(): encoder/packetizer/socket never race.
    private func startSilenceKeepalive() {
        guard silenceTimer == nil else { return }
        if format.isOpus, opusEncoder == nil { opusEncoder = try? NativeOpusEncoder(rate: rate) }
        // 1.10.16 telephony fix: first silence packet goes out
        // synchronously inside SETUP handling, not on the first
        // timer tick. Telephony (Opus 48k) was torn down ~40 ms
        // after SETUP with 0 real packets; every ms of uplink
        // silence at SETUP counts. 48k check: frame = 48000/50
        // = 960 samples = 1920 B PCM, encoder frames 960,
        // seal frames 960 — same 20 ms cadence as 24k/480.
        // 1.10.19 GPT质检阻断修复（谷歌方案）：静音前导禁burst。
        // 首包SETUP同步发防40ms拆流，其余4包由20ms定时器逐包发，
        // 共5包/100ms垫抖动缓冲。静音载荷由现有Opus编码器编码
        // 全零PCM（同encoder同参数，sendSilencePacket内），seq/ts
        // 由packetizer连续递增，真实包继承不重置。
        leadPaddingRemaining = 4
        sendSilencePacket()
        onLog?("\(isCall ? "[CALL-RTP]" : "[SPEECH-CH5]") 静音前导填充：首包同步+定时20ms间隔共5包（禁burst，Opus全零编码）")
        let timer = DispatchSource.makeTimerSource(queue: uplinkQueue)
        timer.schedule(deadline: .now() + 0.02, repeating: 0.02)
        timer.setEventHandler { [weak self] in
            guard let self, self.state == .starting || self.state == .capturing else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if self.leadPaddingRemaining > 0 {
                self.leadPaddingRemaining -= 1
                self.sendSilencePacket()
                return
            }
            guard now - self.lastRealPacketAt >= 0.04 else { return }
            self.sendSilencePacket()
        }
        timer.resume()
        silenceTimer = timer
    }
    /// One 20 ms silence packet; on uplinkQueue only.
    private func sendSilencePacket() {
        if silencePayload == nil {
            let silencePCM = Data(count: rate / 50 * 2)
            if format.isOpus {
                // Never send raw PCM on an Opus stream; retry
                // next tick while the encoder primes.
                guard let encoder = opusEncoder,
                      let encoded = try? encoder.encode(silencePCM) else { return }
                silencePayload = encoded
            } else {
                silencePayload = silencePCM
            }
        }
        guard let payload = silencePayload,
              let wire = try? packetizer.seal(payload, frames: UInt32(rate / 50)) else { return }
        silencePackets += 1
        callMeter?.record(nil)
        if silencePackets == 1 {
            onLog?("\(isCall ? "[CALL-RTP]" : "[SPEECH-CH5]") 麦克风静音保活首包已发（组合「\(combo.label)」，\(rate) Hz \(format.name)，帧长 \(rate / 50)，防 iPhone 立即拆流）")
            if isCall {
                // 1.10.16 call scheme B (谷歌协商): no dual
                // frames; log negotiation facts instead.
                // RTP ts step = frames = rate/50 (48k -> 960).
                let scheme = UserDefaults.standard.object(forKey: "duylCallScheme") as? Int == 1 ? 1 : 0
                onLog?("通话方案\(scheme == 0 ? "A助理双帧" : "B谷歌协商")：telephony \(rate) Hz \(format.name)，RTP时间戳步进 \(rate / 50)，静音载荷 \(payload.count) 字节 前8=\(payload.prefix(8).map { String(format: "%02x", $0) }.joined())，线包 \(wire.count) 字节")
            }
        }
        connection.send(content: wire, completion: .contentProcessed { _ in })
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
        Self.ownerLock.lock()
        guard state == .starting, canMutateSession else { Self.ownerLock.unlock(); return }
        Self.pendingSessionRestore?.cancel(); Self.pendingSessionRestore = nil
        Self.ownerLock.unlock()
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
            guard canMutateSession else { stopOnQueue(); return }
            Self.consecutiveFailures = 0
            if !activeCounted { Self.changeActiveCaptures(1); activeCounted = true }
            markStep("采集中（\(combo.label)）")
            onLog?("手机麦克风采集中：「\(combo.label)」\(format.name) \(rate) Hz 单声道，20ms/包喂回 CarPlay 会话")
            let detail = "「\(combo.label)」\(format.name) \(rate) Hz"
            DispatchQueue.main.async { self.onState?(true, detail) }
        } catch {
            guard canMutateSession else { stopOnQueue(); return }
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
            guard let self, self.canMutateSession, self.state == .starting || self.state == .capturing else { return }
            if self.waitingForCallClose {
                // 仅保护紧跟电话拆流的探针，不把 2 秒延迟关麦和后续 6 秒抑制累加成静音。
                guard ProcessInfo.processInfo.systemUptime - self.comboStartedAt >= self.speechGrace else { return }
                self.waitingForCallClose = false
                self.advanceCombo(reason: "电话收尾后语音流仍在，恢复手机麦兜底")
                return
            }
            // 1.10.21 ch5 stall bounded recovery (GPT plan):
            // lane opened then frames stopped (video log: 11
            // frames then 19s silence). Stall >=1s = suspect
            // (log only); once the lane has been open >=5s and
            // is still stalled (or never framed), one recovery:
            // 65571, wait 250ms, 65572. Dual frames not resent
            // (isCall=false), no loop, no phone fallback.
            if self.isCall, self.combo.isCar, self.carMicIsOpen, self.callMeter?.testing != true {
                let nowStall = ProcessInfo.processInfo.systemUptime
                let lastFrame = self.carFrames > 0 ? self.lastCarFrameAt : self.carOpenedAt
                let stall = nowStall - lastFrame
                if let recoveryAt = self.carRecoveryCompletedAt,
                   CallMicRecoveryPolicy.shouldFallbackToLegacy(
                    recoveryCompleted: true, fallbackAlreadyRequested: self.carLegacyFallbackRequested,
                    secondsWithoutFramesAfterRecovery: nowStall - max(lastFrame, recoveryAt)) {
                    self.carLegacyFallbackRequested = true
                    self.onLog?("[CALL-TX] B 型 ch5 一次关开仍未持续回传，切换到本次实车 A 控制，保留电话下行")
                    Self.carMicFallback?(self.callMeter)
                    return
                }
                if stall >= 1.0, !self.carSuspectLogged {
                    self.carSuspectLogged = true
                    self.onLog?("[CALL-TX] ch5 通道 suspect：\(String(format: "%.1f", stall))s 无 ch5 帧（已收 \(self.carFrames) 帧），不作健康通道复用")
                }
                if stall >= 1.0, nowStall - self.carOpenedAt >= (self.carFrames == 0 ? 2.0 : 5.0), !self.carRecoveryDone {
                    self.carRecoveryDone = true
                    self.onLog?("[CALL-TX] ch5 停流有界恢复：关麦 65571，250ms 后重开 65572（单次，isCall=true 继承通话态）")
                    let recoveryLease = Self.beginCarMicRecovery(ownerID: self.ownerID, isCall: self.isCall, isValid: { self.canMutateSession })
                    self.uplinkQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                        guard let self, self.isCurrentOwner,
                              self.state == .starting || self.state == .capturing,
                              self.carMicIsOpen else { return }
                        if let recoveryLease, Self.endCarMicRecovery(ownerID: self.ownerID, lease: recoveryLease, isCall: self.isCall, isValid: { self.canMutateSession }) {
                            self.carRecoveryCompletedAt = ProcessInfo.processInfo.systemUptime
                            self.onLog?("[CALL-TX] ch5 停流有界恢复：已重开 65572，观察 ch5 是否恢复")
                        }
                    }
                }
            }
            let real = self.sentPackets - self.packetsAtComboStart
            let peak = self.comboPeak
            if !self.hitMarked, real >= 25, peak >= Self.hitPeakThreshold {
                self.hitMarked = true
                UserDefaults.standard.set(self.combo.id,
                    forKey: self.isCall ? "duylMicLastGoodCall" : "duylMicLastGoodVoice")
                if self.combo.isCar {
                    // Variant proven: persist rate x channels.
                    UserDefaults.standard.set(self.settings.effectiveCarRate, forKey: "duylMicCarDetectedRate")
                    UserDefaults.standard.set(self.settings.effectiveCarChannels, forKey: "duylMicCarDetectedChannels")
                    Self.carMicConfirmedSilent = false
                }
                Self.rotationLock.lock(); cursorID = nil; Self.rotationLock.unlock()
                self.onLog?("\(self.isCall ? "[CALL-TX]" : "[SPEECH-CH5]") 麦克风命中组合：「\(self.combo.label)」（真实包 \(real)，峰值电平 \(peak)/32768，已记为上次成功组合）")
                let detail = "「\(self.combo.label)」已喂回 \(self.sentPackets) 包"
                DispatchQueue.main.async { self.onState?(true, detail) }
                return
            }
            // 1.10.16: hit then silent (WeChat call: voice hit
            // but call uplink silent) -> fall to next combo
            // within 1.2 s of no audible window.
            if self.combo.isCar, real > 0, ProcessInfo.processInfo.systemUptime - self.comboStartedAt < self.speechGrace { return }
            if self.hitMarked, self.rotating, !self.deferredAdvance,
               self.comboIndex + 1 < self.combos.count {
                let now = ProcessInfo.processInfo.systemUptime
                // 1.10.20 GPT排序: cancel 1.2s silence death for
                // calls (video VoIP cold start >1.2s), tolerate >=5s.
                let silenceLimit = self.isCall ? 5.0 : 1.2
                if now - self.windowStartedAt >= silenceLimit {
                    if self.windowPeak < Self.hitPeakThreshold {
                        self.hitMarked = false
                        self.advanceCombo(reason: "命中后 \(silenceLimit) 秒无声（通话上行静音），自动切下一组合兜底")
                        return
                    }
                    self.windowPeak = 0; self.windowStartedAt = now
                }
            }
            if self.isCall, !self.hitMarked, self.combo.isCar, real == 0, !self.carOpenDeferred {
                let elapsedCall = ProcessInfo.processInfo.systemUptime - self.comboStartedAt
                if elapsedCall >= Double(self.carProbeMs) / 1000, !self.carMicResent {
                    // 1.10.20 GPT排序: dual frames once per session,
                    // no 800ms resend (resets head-unit audio pipe).
                    self.carMicResent = true
                    self.onLog?("[CALL-TX] 通话探测 \(self.carProbeMs)ms 无 ch5，继续等车机麦，不切手机麦")
                }
                return
            }
            guard self.rotating, !self.hitMarked, !self.deferredAdvance else { return }
            let elapsed = ProcessInfo.processInfo.systemUptime - self.comboStartedAt
            // 1.10.3: car probe is 800 ms, not 3 s (first voice
            // of every round stalled the full 3 s, 1.10.2 log);
            // a variant already confirmed no-ch5 this session
            // fails immediately. Trigger stays on in background
            // and late ch5 switches back (feedCarPCM).
            let carProbe = Self.carMicConfirmedSilent && !self.isCall && self.speechGrace == 0 ? 0.0 : Double(self.carProbeMs) / 1000
            let limit = self.combo.isCar && real == 0 ? carProbe : (peak < Self.hitPeakThreshold ? (self.isCall ? 5.0 : 1.2) : 3.0)
            if elapsed >= limit, real == 0 || peak < Self.hitPeakThreshold {
                let reason = self.combo.isCar && real == 0
                    ? "\(self.carProbeMs)ms 无 ch5 数据"
                    : (real == 0 ? "3 秒无真实包（峰值 \(peak)）" : "\(String(format: "%.1f", elapsed)) 秒只有静音包（真实包 \(real)，峰值 \(peak)/32768 低于命中阈值 \(Self.hitPeakThreshold)，疑 CarAudio 自环）")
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
        guard isCurrentOwner else { finishSuperseded(); return }
        if carMicIsOpen, combo.isCar, carFrames == 0 {
            // Silent: resend open frame + Bluetooth HFP hint
            // (两席定案), then close before switching combo.
            Self.carMicConfirmedSilent = true
            if !carMicResent { carMicResent = true; if !isCall { Self.carMicOpen?(true, isCall, false) } } // 1.10.20 call dual frames once
            onLog?("车机麦本会话确认无 ch5，后续不再等待探测")
            if !Self.carMicSilentHintLogged {
                Self.carMicSilentHintLogged = true
                onLog?("车机麦克风无声提示：蓝牙 HFP 可能抢占车机麦，断开 iPhone 与车机蓝牙后重试")
            }
            Self.closeCarMicLaneNow(ownerID: ownerID)
            carMicIsOpen = false
        } else if carMicIsOpen {
            Self.closeCarMicLaneNow(ownerID: ownerID)
            carMicIsOpen = false
        }
        onLog?("麦克风组合「\(combo.label)」结束判别：真实包 \(sentPackets - packetsAtComboStart)，峰值电平 \(comboPeak)/32768，tap buffer \(tapBuffers)（丢弃 \(tapDropped)），转换输出 \(converterOutFrames) 帧")
        teardownEngine()
        if activeCounted { Self.changeActiveCaptures(-1); activeCounted = false }
        guard rotating, comboIndex + 1 < combos.count else {
            onLog?("麦克风组合「\(combo.label)」失败（\(reason)），\(rotating ? "全部组合已试完，下轮 SETUP 从头再试" : "手动选择不轮换")")
            DispatchQueue.main.async { self.onState?(false, "组合「\(self.combo.label)」失败：\(reason)") }
            if rotating { Self.rotationLock.lock(); cursorID = nil; Self.rotationLock.unlock() }
            // Stay alive on silence keepalive if enabled; else stop.
            if settings.silenceKeepalive { state = .capturing } else { stopOnQueue() }
            return
        }
        onLog?("麦克风组合「\(combo.label)」失败（\(reason)），自动切下一组合")
        comboIndex += 1
        Self.rotationLock.lock(); cursorID = combos[comboIndex].id; Self.rotationLock.unlock()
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
        guard isCurrentOwner else { finishSuperseded(); return }
        onLog?("麦克风组合「\(combo.label)」结束判别：真实包 \(sentPackets - packetsAtComboStart)，峰值电平 \(comboPeak)/32768，tap buffer \(tapBuffers)（丢弃 \(tapDropped)），转换输出 \(converterOutFrames) 帧")
        teardownEngine()
        if activeCounted { Self.changeActiveCaptures(-1); activeCounted = false }
        deferredAdvance = true
        if rotating, comboIndex + 1 < combos.count {
            onLog?("麦克风组合「\(combo.label)」失败（\(reason)），不在本轮连跳，下次 SETUP 试下一组合")
            comboIndex += 1
            Self.rotationLock.lock(); cursorID = combos[comboIndex].id; Self.rotationLock.unlock()
            DispatchQueue.main.async { self.onState?(false, "组合「\(self.combo.label)」待下次 SETUP 测试") }
        } else if rotating {
            onLog?("麦克风组合「\(combo.label)」失败（\(reason)），全部组合已试完，下轮 SETUP 从头再试")
            Self.rotationLock.lock(); cursorID = nil; Self.rotationLock.unlock()
            DispatchQueue.main.async { self.onState?(false, "全部组合已试完，下轮从头再试") }
        } else {
            onLog?("麦克风组合「\(combo.label)」失败（\(reason)），手动选择不轮换")
            DispatchQueue.main.async { self.onState?(false, "组合「\(self.combo.label)」失败：\(reason)") }
        }
        if settings.silenceKeepalive { state = .capturing } else { stopOnQueue() }
    }
    /// Lane fold (嬴政): interleaved stereo may carry signal
    /// on one lane only (AEC reference on the other); averaging
    /// halves it. Pick the louder lane per frame instead.
    static func foldLanes(_ data: Data, channels: Int) -> [Int16] {
        let frameBytes = channels * 2
        guard channels > 0, data.count >= frameBytes else { return [] }
        var mono: [Int16] = []
        mono.reserveCapacity(data.count / frameBytes)
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for frame in 0..<(data.count / frameBytes) {
                var best = 0
                for ch in 0..<channels {
                    let i = frame * frameBytes + ch * 2
                    let value = Int(Int16(bitPattern: UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8))
                    if abs(value) > abs(best) { best = value }
                }
                mono.append(Int16(clamping: best))
            }
        }
        return mono
    }
    /// 1.9.9: head-unit mic PCM (CarLife ch5 / 0x58001), s16le at
    /// the configured/detected rate+channels; lane fold +
    /// linear resample to the uplink rate, 20 ms packets.
    func feedCarPCM(_ data: Data, channel: Int, id: Int) {
        uplinkQueue.async { [weak self] in
            guard let self else { return }
            // 1.10.18 micBytesDroppedWithoutRequest (OpenXPlay
            // default): ch5 PCM arriving with no live uplink
            // request (idle/stopped, or car lane not open) is
            // dropped, never buffered into the next uplink.
            guard self.isCurrentOwner,
                  self.state == .capturing || self.state == .starting,
                  self.carMicIsOpen, !self.combos.isEmpty else {
                self.droppedWithoutRequest += 1
                if self.droppedWithoutRequest == 1 || self.droppedWithoutRequest % 100 == 0 {
                    self.onLog?("车机麦无请求丢包：累计丢弃 \(self.droppedWithoutRequest) 帧 ch5（无上行请求/车机通道未开，OpenXPlay 默认）")
                }
                return
            }
            self.carFrames += 1; self.carBytes += data.count
            self.lastCarFrameAt = ProcessInfo.processInfo.systemUptime
            Self.carMicHoldLock.lock(); Self.ownerLock.lock()
            if self.canMutateSession, Self.carMicHeldOwnerID == self.ownerID {
                Self.carMicLastFrameAt = self.lastCarFrameAt
            }
            Self.ownerLock.unlock(); Self.carMicHoldLock.unlock()
            let channels = self.settings.effectiveCarChannels
            let frameBytes = channels * 2
            guard data.count >= frameBytes else { return }
            let mono = Self.foldLanes(data, channels: channels)
            for sample in mono {
                self.carPeak = max(self.carPeak, abs(Int(sample)))
                if self.combo.isCar { self.comboPeak = max(self.comboPeak, abs(Int(sample))); self.windowPeak = max(self.windowPeak, abs(Int(sample))) }
            }
            let now = ProcessInfo.processInfo.systemUptime
            if self.carFrames == 1 || now - self.carLoggedAt >= 2 {
                self.carLoggedAt = now
                self.onLog?("\(self.isCall ? "[CALL-TX]" : "[SPEECH-CH5]") 车机麦克风数据：ch\(channel) id=\(id) 累计 \(self.carFrames) 帧 \(self.carBytes) 字节，峰值电平 \(self.carPeak)/32768\(self.carPeak == 0 ? "（静音）" : "")，当前组合「\(self.combo.label)」")
                self.carPeak = 0
            }
            // Late ch5 while a phone combo runs switches back.
            if self.state == .capturing, !self.combo.isCar, self.carMicIsOpen,
               self.rotating, self.carPeak > 0,
               let carIndex = self.combos.firstIndex(where: { $0.isCar }) {
                self.onLog?("车机麦 ch5 迟到数据（峰值 \(self.carPeak)/32768），切回车机麦克风组合")
                self.teardownEngine()
                if self.activeCounted { Self.changeActiveCaptures(-1); self.activeCounted = false }
                self.comboIndex = carIndex
                self.comboStartedAt = ProcessInfo.processInfo.systemUptime
                self.packetsAtComboStart = self.sentPackets
                self.hitMarked = false
                self.comboPeak = self.carPeak; self.windowPeak = max(self.windowPeak, self.carPeak)
                self.tapBuffers = 0; self.tapDropped = 0; self.converterOutFrames = 0
                Self.rotationLock.lock(); cursorID = self.combos[carIndex].id; Self.rotationLock.unlock()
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
                callMeter?.record(pcm)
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
                                       log: ((String) -> Void)?, shouldContinue: () -> Bool = { true }) throws {
        guard shouldContinue() else { throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
        let session = AVAudioSession.sharedInstance()
        log?("麦克风会话现状（\(label)）：类别 \(session.category.rawValue)，模式 \(session.mode.rawValue)，选项 \(session.categoryOptions.rawValue)，其他音频播放中=\(session.isOtherAudioPlaying)，secondaryAudioShouldBeSilencedHint=\(session.secondaryAudioShouldBeSilencedHint)，输入路由=\(session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ","))")
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP]
        if mixWithOthers { options.insert(.mixWithOthers) }
        if defaultToSpeaker { options.insert(.defaultToSpeaker) }
        func checkOwner() throws {
            guard shouldContinue() else { throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
        }
        func preferBuiltIn(_ phase: String) {
            guard builtInInput, shouldContinue() else { return }
            guard let builtIn = (session.availableInputs ?? []).first(where: { $0.portType == .builtInMic }) else {
                log?("麦克风选内置输入（\(label)，\(phase)）：可用输入无内置麦克风")
                return
            }
            do {
                try checkOwner()
                try session.setPreferredInput(builtIn)
                // 1.10.5: input alone was ignored while WeChat held
                // the session (route stayed CarAudio, tap peak 3);
                // also pin the built-in data source (bottom mic).
                let sources = builtIn.dataSources ?? []
                if let source = sources.first(where: { $0.orientation == .bottom }) ?? sources.first {
                    try checkOwner()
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
            // 只串行手机会话；系统调用返回时须重新确认本上行仍有效。
            sessionLock.lock(); defer { sessionLock.unlock() }
            guard shouldContinue() else { return ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
            let started = ProcessInfo.processInfo.systemUptime
            defer {
                let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                log?("[音频时序] 手机麦 \(name) 耗时 \(ms)ms，仍有效=\(shouldContinue())")
            }
            do {
                try body()
                try checkOwner()
                preferBuiltIn("激活后复选")
                try checkOwner()
                log?("麦克风会话激活成功（\(label)：\(name)）")
                return nil
            }
            catch {
                log?("麦克风会话激活失败（\(label)：\(name)）：\(error.localizedDescription)\(isCannotInterruptOthers(error) ? "（cannotInterruptOthers，其他应用录音占用）" : "")")
                return error
            }
        }
        // Already playAndRecord (e.g. WeChat holds it): do not
        // change category/mode at all, just activate alongside.
        if session.category == .playAndRecord {
            if attempt("保持现类别仅激活", {
                preferBuiltIn("激活前")
                try checkOwner()
                try session.setActive(true)
            }) == nil { return }
        }
        var lastError: Error?
        lastError = attempt("目标类别 playAndRecord/\(voiceChat ? "voiceChat" : "default")") {
            try session.setCategory(.playAndRecord, mode: voiceChat ? .voiceChat : .default, options: options)
            preferBuiltIn("激活前")
            try checkOwner()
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
            try checkOwner()
            try session.setActive(true)
            preferBuiltIn("激活后")
        }
        if lastError == nil { return }
        for retry in 1...3 {
            Thread.sleep(forTimeInterval: 0.3)
            guard shouldContinue() else { throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
            lastError = attempt("延迟 300ms 重试 \(retry)/3") {
                try session.setCategory(.playAndRecord, mode: voiceChat ? .voiceChat : .default,
                                        options: options.union(.duckOthers))
                preferBuiltIn("重试")
                try checkOwner()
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
    static func waitForBuiltInRoute(label: String, log: ((String) -> Void)?, shouldContinue: () -> Bool = { true }) throws -> Bool {
        guard shouldContinue() else { throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
        let session = AVAudioSession.sharedInstance()
        func ports() -> [AVAudioSession.Port] { session.currentRoute.inputs.map(\.portType) }
        if ports().contains(.builtInMic) { return true }
        guard ports().contains(.carAudio) else { return false }
        log?("麦克风输入路由暂为 CarAudio（\(label)），等待系统切换到内置麦克风…")
        for step in 1...10 {
            Thread.sleep(forTimeInterval: 0.1)
            guard shouldContinue() else { throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
            if step == 5,
               let builtIn = (session.availableInputs ?? []).first(where: { $0.portType == .builtInMic }) {
                sessionLock.lock()
                if shouldContinue() { try? session.setPreferredInput(builtIn) }
                sessionLock.unlock()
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
    static func routeIsSelfLoopInvalid(label: String, log: ((String) -> Void)?, shouldContinue: () -> Bool = { true }) throws -> Bool {
        guard shouldContinue() else { throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute.inputs.map(\.portType)
        let available = (session.availableInputs ?? []).map(\.portType)
        log?("麦克风输入路由判别（\(label)）：路由=\(route.map(\.rawValue).joined(separator: ","))，可用输入=\(available.map(\.rawValue).joined(separator: ","))")
        if route.contains(.builtInMic) || !route.contains(.carAudio) { return false }
        guard shouldContinue() else { throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
        guard available.contains(.builtInMic) else {
            log?("麦克风输入路由为 CarAudio 且无内置麦克风可用（\(label)），判自环无效")
            return true
        }
        if let builtIn = (session.availableInputs ?? []).first(where: { $0.portType == .builtInMic }) {
            sessionLock.lock()
            if shouldContinue() { try? session.setPreferredInput(builtIn) }
            sessionLock.unlock()
        }
        if try waitForBuiltInRoute(label: label, log: log, shouldContinue: shouldContinue) { return false }
        log?("麦克风输入路由仍含 CarAudio 但内置麦克风可用（\(label)），不判无效，以 tap buffer 与峰值电平判别")
        return false
    }
    #endif
    private func startCaptureAttempt(label: String, voiceChat: Bool, voiceProcessing: Bool) throws {
        // 1.10.0: reuse a parked running capture for the same
        // combo across TEARDOWN->re-SETUP; real packets flow
        // immediately instead of after full session/engine setup.
        // Atomic parked claim: slot read+clear+validity in one
        // arbitration section; no second instance can take it.
        Self.sessionLock.lock()
        let claimedParked: AVAudioEngine? = (canMutateSession && Self.parkedComboID == combo.id) ? Self.parkedEngine : nil
        if claimedParked != nil {
            Self.parkedExpiry?.cancel(); Self.parkedExpiry = nil
            Self.parkedEngine = nil; Self.parkedComboID = -1; Self.parkedLease += 1
            if Self.parkedCounted { Self.parkedCounted = false; activeCounted = true }
        }
        Self.sessionLock.unlock()
        if let parked = claimedParked {
            var parkedHandedOff = false
            defer { if !parkedHandedOff { parked.stop(); parked.inputNode.removeTap(onBus: 0) } }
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
                                                builtInInput: combo.builtInInput, log: onLog, shouldContinue: { [weak self] in self?.canMutateSession ?? false })
            }
            if try Self.routeIsSelfLoopInvalid(label: label, log: onLog, shouldContinue: { [weak self] in self?.canMutateSession ?? false }) {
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
            } else {
            Self.sessionLock.lock()
            guard canMutateSession else { Self.sessionLock.unlock(); throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
            if !parked.isRunning {
                parked.prepare()
                guard canMutateSession else { Self.sessionLock.unlock(); throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
                do { try parked.start() } catch { Self.sessionLock.unlock(); throw error }
            }
            guard canMutateSession else { Self.sessionLock.unlock(); throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
            engine = parked
            installedTap = true
            parkedHandedOff = true
            Self.tapSink = self
            Self.sessionLock.unlock()
            registerSessionObservers()
            if !connectionStarted { connection.start(queue: uplinkQueue); connectionStarted = true }
            markStep("复用已运行采集（\(label)）")
            onLog?("麦克风复用跨 SETUP 保持的采集引擎（组合「\(label)」，引擎运行中=\(engine.isRunning)），真实包立即喂回")
            return
            }
            #endif
        }
        Self.sessionLock.lock()
        guard canMutateSession else { Self.sessionLock.unlock(); throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
        Self.discardParked()
        Self.sessionLock.unlock()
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
                                        builtInInput: combo.builtInInput, log: onLog, shouldContinue: { [weak self] in self?.canMutateSession ?? false })
        Self.sessionLock.lock()
        guard canMutateSession else { Self.sessionLock.unlock(); throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
        try? session.setPreferredSampleRate(Double(rate))
        if canMutateSession { try? session.setPreferredIOBufferDuration(0.02) }
        Self.sessionLock.unlock()
        guard canMutateSession else { throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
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
        if try Self.routeIsSelfLoopInvalid(label: label, log: onLog, shouldContinue: { [weak self] in self?.canMutateSession ?? false }) {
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
        try installTap()
        markStep("引擎 prepare（\(label)）")
        Self.sessionLock.lock()
        guard canMutateSession else { Self.sessionLock.unlock(); throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
        engine.prepare()
        markStep("引擎 start（\(label)）")
        guard canMutateSession else { Self.sessionLock.unlock(); throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代")) }
        do { try engine.start() } catch { Self.sessionLock.unlock(); throw error }
        Self.sessionLock.unlock()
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
    private func installTap() throws {
        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
        Self.sessionLock.lock()
        guard canMutateSession else {
            Self.sessionLock.unlock()
            throw ProtocolError.malformed(CWL("麦克风组合已被新上行取代"))
        }
        Self.tapSink = self
        Self.installTap(on: engine)
        installedTap = true
        Self.sessionLock.unlock()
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
        let lastGood = UserDefaults.standard.object(forKey: "duylMicLastGoodVoice") as? Int
        let combo = MicCombo.canonical.first { $0.id == lastGood && !$0.isCar && !$0.voiceProcessing }
            ?? MicCombo.canonical[2]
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
            sessionLock.lock()
            guard parkedEngine == nil else { sessionLock.unlock(); engine.stop(); return }
            parkedLease += 1
            let lease = parkedLease
            parkedEngine = engine; parkedComboID = combo.id
            let work = DispatchWorkItem {
                sessionLock.lock()
                guard parkedEngine === engine, parkedLease == lease else { sessionLock.unlock(); return }
                discardParked()
                sessionLock.unlock()
                log?("麦克风预热引擎到期丢弃（未激活会话，不动音频会话）")
            }
            parkedExpiry = work
            sessionLock.unlock()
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
        do { try installTap() } catch { onLog?("麦克风配置变化重装 tap 被取代，跳过"); return }
        if !engine.isRunning {
            Self.sessionLock.lock()
            if canMutateSession {
                do { try engine.start() } catch {
                    onLog?("麦克风配置变化后重启引擎失败：\(error.localizedDescription)")
                }
            }
            Self.sessionLock.unlock()
        }
    }
    private func teardownEngine() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver); self.configurationObserver = nil }
        for observer in sessionObservers { NotificationCenter.default.removeObserver(observer) }
        sessionObservers.removeAll()
        guard let engine else { return }
        Self.sessionLock.lock(); if Self.tapSink === self { Self.tapSink = nil }; Self.sessionLock.unlock()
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
        Self.sessionLock.lock(); if Self.tapSink === self { Self.tapSink = nil }; Self.sessionLock.unlock()
        Self.sessionLock.lock()
        guard isCurrentOwner else {
            // Superseded: clean up only own engine, never the slot.
            Self.sessionLock.unlock()
            engine.stop()
            if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
            return
        }
        Self.discardParked()
        Self.parkedLease += 1
        let lease = Self.parkedLease
        Self.parkedEngine = engine
        Self.parkedComboID = combo.id
        converter = nil
        let counted = activeCounted
        Self.parkedCounted = counted
        activeCounted = false
        let log = onLog
        let parkedOwnerID = ownerID
        let parked = engine
        let work = DispatchWorkItem {
            Self.sessionLock.lock()
            guard Self.parkedEngine === parked, Self.parkedLease == lease else { Self.sessionLock.unlock(); return }
            Self.discardParked() // settles parkedCounted exactly once
            Self.sessionLock.unlock()
            log?("麦克风保持的采集引擎到期停止，释放会话")
            Self.scheduleSessionRestore(ownerID: parkedOwnerID, onLog: log)
        }
        Self.parkedExpiry = work
        Self.sessionLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
        onLog?("麦克风采集引擎保持运行 8 秒待下次 SETUP 复用（组合「\(combo.label)」）")
    }
    private static func discardParked() {
        sessionLock.lock(); defer { sessionLock.unlock() }
        parkedExpiry?.cancel(); parkedExpiry = nil
        if let parked = parkedEngine {
            parked.stop()
            parked.inputNode.removeTap(onBus: 0)
        }
        parkedEngine = nil; parkedComboID = -1; parkedLease += 1
        if parkedCounted { parkedCounted = false; changeActiveCaptures(-1) }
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
                comboPeak = max(comboPeak, Int(abs(scaled))); windowPeak = max(windowPeak, Int(abs(scaled)))
                let sample = UInt16(bitPattern: Int16(scaled))
                pending.append(UInt8(truncatingIfNeeded: sample >> 8)); pending.append(UInt8(truncatingIfNeeded: sample))
            }
            flushPending()
        } catch {
            failures += 1
            if failures <= 3 { onLog?(CWL("麦克风转换失败：{1}", [String(describing: error.localizedDescription)])) }
        }
    }
    func stop() {
        Self.ownerLock.lock(); invalidated = true; Self.ownerLock.unlock() // synchronous gate close under arbitration lock
        uplinkQueue.async { self.stopOnQueue() }
    }
    /// Idempotent superseded cleanup: timers, engine, count,
    /// connection. Never cursor/lane/session-restore/onState.
    private func finishSuperseded() {
        guard state != .stopped else { return }
        state = .stopped; generation += 1
        if carMicIsOpen {
            // Recycle lane still owned by self (owner-checked
            // inside); no-op if new instance already claimed it.
            Self.releaseCarMicLaneDelayed(ownerID: ownerID, onLog: onLog)
            carMicIsOpen = false
        }
        watchdog?.cancel(); watchdog = nil
        silenceTimer?.cancel(); silenceTimer = nil
        teardownEngine()
        if activeCounted { Self.changeActiveCaptures(-1); activeCounted = false }
        connection.cancel(); pending.removeAll()
        onLog?("[GEN-CHK] 旧上行已被新 SETUP 取代，静默清理不扰新通话")
    }
    private func stopOnQueue() {
        guard state != .stopped else { return }
        if !isCurrentOwner { finishSuperseded(); return }
        let wasCapturing = state == .capturing
        // TEARDOWN before a level-verified hit counts as combo
        // failure (silent packets included): next SETUP tries
        // the next combo.
        // 1.10.16 telephony: car combo torn down in <500 ms
        // with 0 real packets at 48k is the ~40 ms telephony
        // teardown, not a car-mic failure — keep the cursor on
        // the car combo so the re-SETUP reuses the held lane
        // instead of burning the round on phone fallback.
        let telephonyFastTeardown = combo.isCar && rate == 48000
            && sentPackets == packetsAtComboStart
            && ProcessInfo.processInfo.systemUptime - comboStartedAt < 0.5
        if speechGrace > 0, combo.isCar, !hitMarked, waitingForCallClose || ProcessInfo.processInfo.systemUptime - comboStartedAt < speechGrace {
            onLog?("[SPEECH-CH5] 短语音流已拆，不推进手机麦游标")
        } else if telephonyFastTeardown {
            Self.rotationLock.lock(); cursorID = combo.id; Self.rotationLock.unlock()
            onLog?("麦克风上行被拆（telephony 48k 快速拆流，真实包 0），游标保持车机组合，重 SETUP 复用保持开麦通道")
        } else if rotating, !hitMarked, deferredAdvance {
            onLog?("麦克风上行被拆（本轮启动失败已推进游标），下次 SETUP 试下一组合或从头再试")
        } else if rotating, !hitMarked, comboIndex + 1 < combos.count {
            Self.rotationLock.lock(); cursorID = combos[comboIndex + 1].id; Self.rotationLock.unlock()
            onLog?("麦克风上行被拆（组合「\(combo.label)」未命中：真实包 \(sentPackets - packetsAtComboStart)，峰值 \(comboPeak)/32768），下次 SETUP 试下一组合")
        } else if rotating, !hitMarked {
            Self.rotationLock.lock(); cursorID = nil; Self.rotationLock.unlock()
            onLog?("麦克风上行被拆（全部组合已试完未命中），下轮 SETUP 从头再试")
        }
        if carMicIsOpen {
            // 1.10.16: TEARDOWN keeps the car lane open 2 s;
            // telephony re-SETUP reuses it instead of paying
            // head-unit lane restart inside a ~40 ms window.
            Self.releaseCarMicLaneDelayed(ownerID: ownerID, onLog: onLog)
            carMicIsOpen = false
        }
        state = .stopped
        generation += 1
        watchdog?.cancel(); watchdog = nil
        silenceTimer?.cancel(); silenceTimer = nil
        // Keep a running phone capture alive across the
        // TEARDOWN->re-SETUP retry; car combo holds no engine.
        let park = wasCapturing && !combo.isCar && engine?.isRunning == true
        if park { parkEngine() } else { teardownEngine() }
        connection.cancel(); pending.removeAll()
        markStep("已停止")
        if isCall, combo.isCar {
            onLog?("[CALL-TX] 结束统计：车机麦 \(carFrames) 帧 / \(carBytes) 字节，采集编码 \(sentPackets) 包，补静音 \(silencePackets) 包，峰值 \(comboPeak)")
        }
        if wasCapturing, !combo.isCar {
            if activeCounted { Self.changeActiveCaptures(-1); activeCounted = false }
            if sentPackets > 0 || Self.cycleLogDue() {
                onLog?("麦克风已停止（组合「\(combo.label)」），本轮喂回 \(sentPackets) 包（静音保活 \(silencePackets) 包，车机麦 \(carFrames) 帧）")
            }
            DispatchQueue.main.async { self.onState?(false, CWL("已停止")) }
            if !park { Self.scheduleSessionRestore(ownerID: ownerID, onLog: onLog) }
        }
    }
    /// 1.9.6: after the uplink ends, hand the audio session back
    /// (playback+mix for the keep-alive, or deactivate notifying
    /// others) so WeChat etc. can record again. Delayed 1.5 s
    /// and cancelled by the next capture, so the SETUP/TEARDOWN
    /// loop does not flip the category every 200 ms.
    private static func scheduleSessionRestore(ownerID: UUID, onLog: ((String) -> Void)?) {
        ownerLock.lock(); defer { ownerLock.unlock() }
        guard currentOwnerID == ownerID else { return }
        pendingSessionRestore?.cancel()
        let work = DispatchWorkItem {
            ownerLock.lock()
            guard currentOwnerID == ownerID else { ownerLock.unlock(); return }
            pendingSessionRestore = nil
            ownerLock.unlock()
            #if os(iOS)
            sessionLock.lock(); defer { sessionLock.unlock() }
            func ownsSession() -> Bool {
                ownerLock.lock(); defer { ownerLock.unlock() }
                return currentOwnerID == ownerID
            }
            guard ownsSession(), !hasActiveCapture else { return }
            let session = AVAudioSession.sharedInstance()
            guard session.category == .playAndRecord, ownsSession() else { return }
            if BackgroundKeepAlive.holdsAudioSession {
                try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                guard ownsSession() else { return }
                try? session.setActive(true)
                onLog?("麦克风会话已降回播放（后台保持继续），不再占用麦克风")
            } else {
                BackgroundKeepAlive.performIfNotHolding {
                    guard ownsSession() else { return }
                    try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                    guard ownsSession() else { return }
                    try? session.setActive(false, options: .notifyOthersOnDeactivation)
                }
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
    /// 1.10.8: same 65572/65571 open/close as live uplink.
    static var carMicOpen: ((Bool, Bool, Bool) -> Void)?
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
            for sample in NativeMicrophone.foldLanes(data, channels: channels) {
                self.peak = max(self.peak, abs(Int(sample)))
                self.frames += 1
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
            Self.carMicOpen?(true, false, false)
            self.onLog?("麦克风自动测试车机麦：已发开麦 65572，等待 ch5 PCM")
            queue.asyncAfter(deadline: .now() + 1.5) {
                // Silent at halfway: resend open + BT hint.
                if self.peak < 256 {
                    Self.carMicOpen?(true, false, false)
                    self.onLog?("车机麦克风测试：1.5 秒内未检测到有效电平，继续等 ch5")
                }
            }
            queue.asyncAfter(deadline: .now() + 3) {
                Self.carMicOpen?(false, false, false)
                if self.peak >= 256 {
                    UserDefaults.standard.set(self.settings.effectiveCarRate, forKey: "duylMicCarDetectedRate")
                    UserDefaults.standard.set(self.settings.effectiveCarChannels, forKey: "duylMicCarDetectedChannels")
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
                                                        builtInInput: combo.builtInInput, log: onLog, shouldContinue: { [weak self] in self?.generation == gen })
            let route = session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
            if try NativeMicrophone.routeIsSelfLoopInvalid(label: combo.label, log: onLog, shouldContinue: { [weak self] in self?.generation == gen }) {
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
