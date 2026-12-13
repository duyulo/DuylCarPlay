import Foundation
import OpenCfMotoCore

// Only the app's value types are reproduced; bridge, signer, protocol, sockets and engine are production code.
struct TailingPhoneInfo { let model = "iPhone" }
enum PxcConnection { struct MediaSize { let width: Int; let height: Int; let fps: Int } }
private enum Failure: Error { case check(String) }
private func expect(_ condition: @autoclosure () throws -> Bool, _ label: String) throws {
    guard try condition() else { throw Failure.check(label) }
    print("PASS " + label)
}
private final class ResultBox: @unchecked Sendable {
    let lock = NSLock(); var error: Error?
    func set(_ value: Error) { lock.lock(); error = value; lock.unlock() }
    func check() throws { lock.lock(); defer { lock.unlock() }; if let error { throw error } }
}
@main struct EasyConnBridgeSmoke {
    static func readControl(_ socket: TailingSocket, expected: UInt32) throws -> TailingProtocol.Control {
        for _ in 0..<20 {
            let frame = try TailingProtocol.readControl { try socket.readExactly($0, timeout: 5) }
            if frame.command == 0x70000000 {
                try socket.write(TailingProtocol.control(0x70000001)); continue
            }
            try expect(frame.command == expected, String(format: "control reply 0x%08x", expected))
            return frame
        }
        throw Failure.check("too many heartbeats")
    }
    static func readMedia(_ socket: TailingSocket, expected: UInt16) throws -> Data {
        let header = try socket.readExactly(8, timeout: 5)
        try expect(header.uint16LE(0) == expected && header.uint32LE(4) == 0, "media reply \(expected), legacy zero token")
        return try socket.readExactly(Int(header.uint16LE(2)), timeout: 5)
    }
    static func main() throws {
        setbuf(stdout, nil)
        // Hard overall timeout also catches accidental deadlock in start/stop, not merely network reads.
        DispatchQueue.global().asyncAfter(deadline: .now() + 90) { fputs("FAIL adapter timeout\n", stderr); exit(2) }
        for round in 1...4 {
            try runRound()
            print("PASS reconnect round \(round): fresh handshake, canvas, frame bytes and port release")
        }
        try cancelDuringProbe()
    }
    static func cancelDuringProbe() throws {
        let bridge = EasyConnLegacyBridge(localIP: "198.18.0.1", targetIP: "198.18.0.2", port: 10931,
            phone: TailingPhoneInfo(), log: { print($0) })
        let finished = DispatchSemaphore(value: 0), result = ResultBox()
        DispatchQueue.global().async {
            defer { finished.signal() }
            do { try bridge.start(); result.set(Failure.check("unavailable dash unexpectedly connected")) }
            catch TailingError.closed { }
            catch { result.set(error) }
        }
        Thread.sleep(forTimeInterval: 0.15)
        bridge.close()
        try expect(finished.wait(timeout: .now() + 3) == .success, "stop interrupts unavailable-dash probe")
        try result.check()
        try runRound()
        print("PASS cancellation during probe followed by real TCP reconnect")
    }
    static func runRound() throws {
        let phoneIP = "198.18.0.1", dashIP = "198.18.0.2"
        let server = try POSIXNetworkProvider(options: .init(bindHost: dashIP)).openListener(port: 10931)
        defer { server.close() }
        let result = ResultBox(), finished = DispatchSemaphore(value: 0)
        let frame = Data([0,0,0,1,0x65,0x88,0x84,0x21])
        Task.detached {
            defer { finished.signal() }
            do {
                let probe = try await server.accept()
                print("Simulator accepted probe from \(probe.remoteEndpoint)")
                defer { probe.close() }
                let head = try await probe.read(exactly: 16)
                let payload = try await probe.read(exactly: Int(head.uint32LE(4)) - 16)
                let request = TailingProtocol.Control(command: head.uint32LE(0), identifier: head.uint32LE(12), payload: payload)
                let object = try TailingProtocol.object(request.payload)
                try expect(request.command == 0x70000010 && object["phoneType"] as? String == "Android" &&
                           object["packageName"] as? String == "com.cfmoto.cfmotointernational", "legacy probe + custom port")
                try await probe.write(TailingProtocol.control(0x70000011, payload: Data("{\"status\":true}".utf8)))
                let ctrl = try TailingSocket.create()
                try ctrl.connect(localIP: dashIP, remoteIP: phoneIP, port: 10922)
                defer { ctrl.close() }
                try ctrl.write(TailingProtocol.control(0x10000))
                _ = try readControl(ctrl, expected: 0x10001)
                let info: [String: Any] = ["HUID":"TEST552X", "HUName":"RFKJ03-3320", "channel":"37603",
                    "sdkVersion":"0.9.21", "pxcVersion":"1.0.2", "package_name":"linux_no_package", "supportScreenTouch":false]
                try ctrl.write(TailingProtocol.control(0x10010, payload: TailingProtocol.json(info)))
                let reply = try TailingProtocol.object(readControl(ctrl, expected: 0x10011).payload)
                try expect(reply["phoneOs"] as? String == "Android" && reply["versionCode"] as? Int == 126, "legacy CLIENT_INFO identity")
                try expect((reply["pubkey"] as? String)?.count == 216 && (reply["encryptedHUID"] as? String)?.count == 172, "RSA-1024 wire field sizes")
                try ctrl.write(TailingProtocol.control(0x10040))
                _ = try readControl(ctrl, expected: 0x10041)
                try ctrl.write(TailingProtocol.control(0x10450))
                try expect(readControl(ctrl, expected: 0x10451).payload.isEmpty, "HU_QUERY_TIME empty acknowledgment")
                try ctrl.write(TailingProtocol.control(0x103e0, payload: Data("{\"sn\":\"TEST\"}".utf8)))
                _ = try readControl(ctrl, expected: 0x103e1)
                _ = try readControl(ctrl, expected: 0x201c0)
                let media = try TailingSocket.create(), video = try TailingSocket.create()
                defer { media.close(); video.close() }
                try media.connect(localIP: dashIP, remoteIP: phoneIP, port: 10921)
                try video.connect(localIP: dashIP, remoteIP: phoneIP, port: 10920)
                var capture = Data(); capture.appendLE(UInt16(800)); capture.appendLE(UInt16(480))
                capture.appendLE(UInt32(30)); capture.appendLE(UInt32(2))
                try media.write(TailingProtocol.auxiliary(16, token: 123, payload: capture))
                let config = try readMedia(media, expected: 17)
                try expect(config.uint16LE(4) == 800 && config.uint16LE(6) == 480, "800x480 canvas reply")
                // Exercise 128 instead of only 112: the old path did not handle it.
                try video.write(TailingProtocol.auxiliary(128, token: 456))
                _ = try readMedia(video, expected: 129)
                for channel in [video, media, video] {
                    try channel.write(TailingProtocol.auxiliary(114))
                    let size = try channel.readExactly(4).uint32LE(0)
                    try expect(size == UInt32(frame.count), "pull replied on requesting socket")
                    try expect(channel.readExactly(Int(size)) == frame, "Annex B bytes reach simulated instrument")
                }
            } catch { print("FAIL simulator: \(error)"); result.set(error) }
        }
        let bridge = EasyConnLegacyBridge(localIP: phoneIP, targetIP: dashIP, port: 10931,
            phone: TailingPhoneInfo(), log: { print($0) })
        defer { bridge.close() }
        try bridge.start()
        try expect(bridge.mediaSize.width == 800 && bridge.mediaSize.height == 480, "adapter receives negotiated canvas")
        for _ in 0..<3 {
            try bridge.waitForH264Request()
            try bridge.sendH264(frame, keyframe: true)
        }
        try expect(finished.wait(timeout: .now() + 8) == .success, "simulated instrument completed")
        try result.check()
        bridge.close()
        for port in [UInt16(10920),10921,10922] {
            let rebound = try TailingSocket.listening(localIP: phoneIP, port: port)
            rebound.close()
        }
        try expect(true, "stop releases all three listener ports")
        do { try bridge.waitForH264Request(); throw Failure.check("closed wait succeeded") }
        catch TailingError.closed { print("PASS cancellation wakes producer") }
        print("PASS real EasyConn adapter/engine TCP transcript (not a physical display test)")
    }
}