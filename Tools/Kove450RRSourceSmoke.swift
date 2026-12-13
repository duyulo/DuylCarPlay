import Foundation
import CryptoKit
import VideoToolbox

// Touch is outside the video lifecycle exercised here.
enum CarPlayInfo {
    struct TouchContact {}
    enum HID { static let touch = "test" }
    static func touchReport(_ contacts: [TouchContact]) -> Data { Data() }
}

private func plist(_ value: [String: Any]) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
}
private func dictionary(_ data: Data) throws -> [String: Any] {
    guard let value = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    else { throw Failure(message: "expected a property list dictionary") }
    return value
}
private func connect(_ port: UInt16) throws -> TailingSocket {
    let socket = try TailingSocket.create()
    try socket.connect(localIP: "127.0.0.1", remoteIP: "127.0.0.1", port: port)
    return socket
}
private func header(_ size: Int, kind: UInt8) -> Data {
    var data = Data(count: 128)
    for offset in 0..<4 { data[offset] = UInt8(truncatingIfNeeded: size >> (8 * offset)) }
    data[4] = kind
    return data
}

// Synthetic, independently decodable IDR followed by a different picture in the same sequence.
private struct ScreenPictures {
    let config: Data, first: Data, second: Data
    init(phase: Int) throws {
        let source = try SyntheticSource(width: 160, height: 96)
        let idr = try source.frame(phase: phase, key: true)
        let delta = try source.frame(phase: (phase + 1) % 4)
        let units = try AnnexB.units(in: idr.data)
        var sets = VideoParameterSets(codec: .h264)
        for unit in units { sets.absorb(unit) }
        let avcc = try sets.decoderConfigurationRecord()
        config = header(avcc.count, kind: 1) + avcc
        first = try AnnexB.lengthPrefixed(units.filter { VideoCodec.h264.parameterSet($0) == nil })
        second = try AnnexB.lengthPrefixed(AnnexB.units(in: delta.data).filter { VideoCodec.h264.parameterSet($0) == nil })
    }
}
private func sealed(_ picture: Data, secret: SymmetricKey, id: UInt64, counter: UInt64) throws -> Data {
    let key = PairVerify.derive(secret, salt: "DataStream-Salt\(id)", info: "DataStream-Output-Encryption-Key")
    let head = header(picture.count + 16, kind: 0)
    let nonce = Data(count: 4) + Data((0..<8).map { UInt8(truncatingIfNeeded: counter >> (8 * $0)) })
    let box = try ChaChaPoly.seal(picture, using: key, nonce: .init(data: nonce), authenticating: head)
    return head + box.ciphertext + box.tag
}

// Verify a fresh decoded pixel for each picture. The probe is replaced with each source.
private final class PictureProbe {
    private var sets = VideoParameterSets(codec: .h264)
    private var decoder: TailingH264Decoder?
    private let image = Box<CVPixelBuffer?>(nil), failure = Box<Error?>(nil)
    private var frame: Int64 = 0
    func receive(_ data: Data, codec: VideoCodec) throws -> Int? {
        try expect(codec == .h264, "unexpected source codec")
        let units = try AnnexB.units(in: data)
        for unit in units { sets.absorb(unit) }
        let pictures = units.filter { codec.parameterSet($0) == nil }
        guard !pictures.isEmpty else { return nil }
        let key = pictures.contains(where: codec.isRandomAccess)
        if decoder == nil {
            try expect(key && sets.isComplete, "replacement requires its own parameter sets and IDR")
            decoder = try TailingH264Decoder(configuration: sets.decoderConfigurationRecord(),
                output: { [image] in image.set($0) }, failure: { [failure] in failure.set($0) })
        }
        image.set(nil); failure.set(nil); frame += 1
        try decoder!.decode(AnnexB.lengthPrefixed(pictures), presentationTimeMicroseconds: frame * 33_333, isKeyframe: key)
        decoder!.waitForFrames()
        if let error = failure.get() { throw error }
        guard let pixel = image.get(), CVPixelBufferGetWidth(pixel) == 160, CVPixelBufferGetHeight(pixel) == 96,
              CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA else { throw Failure(message: "missing current image") }
        CVPixelBufferLockBaseAddress(pixel, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        let offset = 20 * CVPixelBufferGetBytesPerRow(pixel) + 20 * 4
        let sample = CVPixelBufferGetBaseAddress(pixel)!.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
        let rgb = [sample[2], sample[1], sample[0]]
        let colors = [[1,0,0], [0,1,0], [0,0,1], [1,1,0]]
        guard let phase = colors.firstIndex(where: { zip($0, rgb).allSatisfy { $0.0 == 1 ? $0.1 > 190 : $0.1 < 65 } })
        else { throw Failure(message: "wrong decoded color") }
        return phase
    }
}

@main struct Kove450RRSourceSmoke {
    static func main() throws {
        let queue = DispatchQueue(label: "test.carplay.video")
        let secret = SymmetricKey(size: .bits256)
        let history = CarPlayMediaSession.VerifiedMediaStreams(), lease = KoveVideoSourceLease()
        func newMedia(_ key: SymmetricKey, _ streams: CarPlayMediaSession.VerifiedMediaStreams) -> CarPlayMediaSession {
            CarPlayMediaSession(queue: queue, secret: key, peerAddress: "127.0.0.1", audioEnabled: false, hevc: false, verifiedStreams: streams)
        }
        var session = newMedia(secret, history)
        defer { queue.sync { session.stop() } }
        let notified = DispatchSemaphore(value: 0), picture = DispatchSemaphore(value: 0)
        var changes: [(UUID, Bool)] = [], colors: [Int] = [], logs: [String] = []
        var probe = PictureProbe(), failure: Error?
        func observe() {
            session.onLog = { logs.append($0) }
            session.onVideoSourceState = { id, active in
                if active { _ = lease.begin(id); probe = PictureProbe() } else { _ = lease.end(id) }
                changes.append((id, active)); notified.signal()
            }
            session.onVideo = { data, codec in
                do { if let color = try probe.receive(data, codec: codec) { colors.append(color); picture.signal() } }
                catch { failure = error; picture.signal() }
            }
        }
        func initial() throws -> UInt16 {
            let reply = try queue.sync { try dictionary(session.setup(plist(["timingPort": 0]))) }
            guard let port = (reply["eventPort"] as? NSNumber)?.uint16Value else { throw Failure(message: "missing event port") }
            return port
        }
        func setup(_ stream: UInt64) throws -> UInt16 {
            let reply = try queue.sync { try dictionary(session.setup(plist(["streams": [["type": 110, "streamConnectionID": stream]]]))) }
            guard let port = ((reply["streams"] as? [[String: Any]])?.first?["dataPort"] as? NSNumber)?.uint16Value
            else { throw Failure(message: "missing video port") }
            return port
        }
        var index = 0, decoded = 0
        @discardableResult func next(_ active: Bool, _ id: UUID? = nil) throws -> UUID {
            try expect(notified.wait(timeout: .now() + 4) == .success, "missing lifecycle transition \(index)")
            let change = queue.sync { changes[index] }
            try expect(change.1 == active && (id == nil || change.0 == id), "unexpected owner or transition")
            index += 1
            return change.0
        }
        func nextPicture(_ expected: Int) throws {
            try expect(picture.wait(timeout: .now() + 4) == .success, "missing decoded image")
            try queue.sync {
                if let failure { throw failure }
                try expect(colors[decoded] == expected, "old or incorrect decoded image")
            }
            decoded += 1
        }
        func refusedID(_ id: UInt64) throws {
            do { _ = try setup(id); throw Failure(message: "retired stream ID reused") }
            catch CarPlayMediaSession.VerifiedMediaStreams.Refusal.reusedID {}
        }
        func retired(_ port: UInt16, id: UInt64, reason: String) throws {
            do {
                let old = try connect(port); defer { old.close() }
                _ = try old.readExactly(1, timeout: 1)
                throw Failure(message: "retired port produced data")
            } catch TailingError.system(_, let e) where [ECONNREFUSED, ECONNRESET].contains(e) {}
            catch TailingError.closed {}
            try refusedID(id)
            try expect(queue.sync { logs.contains(where: { $0.contains(reason) }) && changes.count == index && colors.count == decoded },
                       "retired port started output or lost close reason \(reason)")
        }
        observe()
        func eventReader(_ key: SymmetricKey) -> ControlCipher {
            ControlCipher(readKey: PairVerify.derive(key, salt: "Events-Salt", info: "Events-Write-Encryption-Key"),
                         writeKey: PairVerify.derive(key, salt: "Events-Salt", info: "Events-Read-Encryption-Key"))
        }
        var event = try connect(initial()); defer { event.close() }
        var eventCipher = eventReader(secret)
        func expectKeyRequest() throws {
            let head = try event.readExactly(2, timeout: 4)
            let length = Int(head[0]) | Int(head[1]) << 8
            var parser = RTSPParser()
            let request = try parser.append(eventCipher.receive(head + event.readExactly(length + 16, timeout: 1))).first
            try expect(request?.method == "POST" && request?.target == "/command", "expected encrypted event command")
            try expect(try dictionary(request!.body)["type"] as? String == "forceKeyFrame", "expected a keyframe request")
        }
        let frames = try ScreenPictures(phase: 0), replacement = try ScreenPictures(phase: 2)
        let firstID: UInt64 = 0xf123456789abcdef
        let port = try setup(firstID), first = try connect(port), a = try next(true)
        try expectKeyRequest() // silent first TCP still asks the iPhone
        let firstWire = try sealed(frames.first, secret: secret, id: firstID, counter: 0)
        try first.write(frames.config + firstWire.prefix(71)); try first.write(Data(firstWire.dropFirst(71)))
        try nextPicture(0)
        for bad in [NSNumber(value: true), NSNumber(value: 1.5)] {
            do {
                _ = try queue.sync { try session.setup(plist(["streams": [["type": 110, "streamConnectionID": bad]]])) }
                throw Failure(message: "non-integer stream ID accepted")
            } catch ProtocolError.malformed {}
        }
        try expect(try setup(firstID) == port, "live SETUP retransmission changed the port")
        try first.write(sealed(frames.second, secret: secret, id: firstID, counter: 1))
        try nextPicture(1)
        let audioOnly = try queue.sync { try session.teardown(plist(["streams": [["type": 100]]])) }
        try expect(!audioOnly && lease.accepts(a), "audio-only TEARDOWN interrupted static video")
        first.close(); try next(false, a)
        try retired(port, id: firstID, reason: "EOF at record boundary")

        let resumedPort = try setup(2), resumed = try connect(resumedPort), b = try next(true)
        try expect(a != b && lease.accepts(b), "fresh TCP owner")
        try resumed.write(replacement.config) // parameter sets are not a picture
        try expectKeyRequest()
        try resumed.write(sealed(replacement.first, secret: secret, id: 2, counter: 0))
        try nextPicture(2)
        try resumed.write(sealed(replacement.second, secret: secret, id: 2, counter: 1))
        try nextPicture(3)
        do { _ = try event.readExactly(1, timeout: 3.3); throw Failure(message: "retry from an old or recovered connection") }
        catch TailingError.timeout {}
        try expect(lease.accepts(b), "quiet page lost its source")
        // Replacement while a TCP owner exists; a late close cannot retire its successor.
        let thirdPort = try setup(3); try next(false, b)
        let third = try connect(thirdPort), c = try next(true)
        resumed.close()
        try third.write(frames.config + sealed(frames.first, secret: secret, id: 3, counter: 0)); try nextPicture(0)
        try expect(lease.accepts(c) && lease.end(b) == nil, "old close displaced the new owner")
        var damaged = try sealed(frames.second, secret: secret, id: 3, counter: 1)
        damaged[damaged.count - 1] ^= 1
        try third.write(damaged); try next(false, c); third.close()
        try retired(thirdPort, id: 3, reason: "rejected record")

        for (id, count) in [(UInt64(4), 53), (UInt64(5), 131)] {
            let port = try setup(id), truncated = try connect(port), owner = try next(true)
            let wire = try sealed(frames.first, secret: secret, id: id, counter: 0)
            try truncated.write(Data(wire.prefix(count))); truncated.close(); try next(false, owner)
            try retired(port, id: id, reason: "EOF inside record")
        }
        let last = try connect(setup(6)), d = try next(true)
        try last.write(replacement.config + sealed(replacement.first, secret: secret, id: 6, counter: 0)); try nextPicture(2)
        let videoOnly = try queue.sync { try session.teardown(plist(["streams": [["type": 110]]])) }
        try next(false, d); last.close()
        try expect(!videoOnly && !lease.accepts(d), "video-only TEARDOWN")
        let full = try connect(setup(7)), e = try next(true)
        try expect(try queue.sync { try session.teardown(Data()) }, "full TEARDOWN")
        try next(false, e); full.close()
        queue.sync { session.stop(); session = newMedia(secret, history); observe() }
        let retiredEvent = try connect(initial()); defer { retiredEvent.close() }
        do { _ = try retiredEvent.readExactly(1, timeout: 1); throw Failure(message: "event cipher restarted with old keys") }
        catch TailingError.closed {} catch TailingError.system(_, ECONNRESET) {}
        try expect(queue.sync { !session.hasEventChannel }, "retired event accepted")
        try refusedID(firstID) // same pair-verified control session even after full media teardown
        let final = try connect(setup(8)), f = try next(true)
        try final.write(frames.config + sealed(frames.first, secret: secret, id: 8, counter: 0)); try nextPicture(0)
        queue.sync { session.stop(); session.stop() }; try next(false, f); final.close()
        event.close()
        let freshSecret = SymmetricKey(size: .bits256)
        queue.sync { session = newMedia(freshSecret, .init()); observe() }
        event = try connect(initial()); eventCipher = eventReader(freshSecret)
        let fresh = try connect(setup(firstID)), g = try next(true)
        try expectKeyRequest()
        try fresh.write(replacement.config + sealed(replacement.first, secret: freshSecret, id: firstID, counter: 0))
        try nextPicture(2)
        queue.sync { session.stop() }; try next(false, g); fresh.close()
        try expect(queue.sync { changes.count == index && colors.count == decoded }, "duplicate end or extra image")
        let old = lease.begin(a), current = lease.begin(b)
        try expect(!lease.isCurrent(old) && lease.isCurrent(current) && lease.end(a) == nil, "stale UI owner")
        guard let waiting = lease.end(b) else { throw Failure(message: "missing end token") }
        lease.invalidate()
        try expect(!lease.isCurrent(current) && !lease.isCurrent(waiting) && !lease.accepts(b), "receiver stop")
        print("PASS source: \(decoded) independently decoded color pictures, 3 encrypted forceKeyFrame requests, clean/partial/rejected streams, retired ports, fresh SETUP and fresh control keys, teardown and stale callbacks")

        // NativeReceiver omits verified streams for the browser and other models.
        // A normal EOF leaves their listener available; the source continues its record counter.
        let legacyKey = SymmetricKey(size: .bits256), closed = DispatchSemaphore(value: 0)
        queue.sync {
            session = CarPlayMediaSession(queue: queue, secret: legacyKey, peerAddress: "127.0.0.1", audioEnabled: false, hevc: false)
            probe = PictureProbe()
            observe()
            session.onLog = { if $0 == CWL("视频通道已关闭") { closed.signal() } }
        }
        _ = try initial()
        let legacyID: UInt64 = 9
        let legacyPort = try setup(legacyID), firstPeer = try connect(legacyPort)
        defer { firstPeer.close() }
        try firstPeer.write(frames.config + sealed(frames.first, secret: legacyKey, id: legacyID, counter: 0))
        try nextPicture(0)
        firstPeer.close()
        try expect(closed.wait(timeout: .now() + 3) == .success, "legacy connection closed normally")
        let secondPeer = try connect(legacyPort)
        defer { secondPeer.close() }
        try secondPeer.write(sealed(frames.second, secret: legacyKey, id: legacyID, counter: 1))
        try nextPicture(1)
        try expect(queue.sync { changes.count == index && session.videoSourceID == nil && !session.videoSourceActive },
                   "legacy output entered the 450RR video lifecycle")
        print("PASS legacy source: two decoded pictures across EOF on the original listener, no 450RR source callbacks")
    }
}
