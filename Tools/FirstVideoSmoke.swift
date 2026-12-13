import CryptoKit
import Darwin
import Foundation

// The native smoke binary omits the app's HID capability builder and never sends touch input.
enum CarPlayInfo {
    enum HID { static let touch = "2a2a2a2a" }
    struct TouchContact {}
    static func touchReport(_ contacts: [TouchContact]) -> Data { preconditionFailure("Unexpected touch input") }
}

@main
struct FirstVideoSmoke {
    enum Failure: Error { case socket, setup, noRequest }

    static func connect(to port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.socket }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { close(fd); throw Failure.socket }
        return fd
    }

    static func test(videoFirst: Bool, verified: Bool) throws {
        let queue = DispatchQueue(label: "CarWithin.first-video-test")
        let media = CarPlayMediaSession(queue: queue, secret: SymmetricKey(size: .bits256),
                                        peerAddress: "127.0.0.1", audioEnabled: false, hevc: false,
                                        verifiedStreams: verified ? .init() : nil)
        let requestSent = DispatchSemaphore(value: 0)
        media.onLog = { message in
            if message == CWL("等待首帧：视频 TCP 已读 {1} 字节，第 {2} 次关键帧请求{3}", ["0", "1", CWL("已发送")]) {
                requestSent.signal()
            }
        }
        defer { queue.sync { media.stop() } }
        func setup(_ request: [String: Any]) throws -> [String: Any] {
            let body = try PropertyListSerialization.data(fromPropertyList: request, format: .binary, options: 0)
            let response = try queue.sync { try media.setup(body) }
            guard let fields = try PropertyListSerialization.propertyList(from: response, format: nil) as? [String: Any] else {
                throw Failure.setup
            }
            return fields
        }
        guard let eventPort = try setup([:])["eventPort"] as? NSNumber,
              let streams = try setup(["streams": [["type": 110, "streamConnectionID": 1]]])["streams"] as? [[String: Any]],
              let videoPort = streams.first?["dataPort"] as? NSNumber else { throw Failure.setup }
        let first = try connect(to: (videoFirst ? videoPort : eventPort).uint16Value)
        defer { close(first) }
        // The previous code consumed both attempts after two and five seconds.
        if videoFirst { Thread.sleep(forTimeInterval: 6) }
        let second = try connect(to: (videoFirst ? eventPort : videoPort).uint16Value)
        defer { close(second) }
        let event = videoFirst ? second : first
        var ready = pollfd(fd: event, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 4_000) == 1 else { throw Failure.noRequest }
        var bytes = [UInt8](repeating: 0, count: 4096)
        guard recv(event, &bytes, bytes.count, 0) > 0 else { throw Failure.noRequest }
        guard requestSent.wait(timeout: .now() + 1) == .success else { throw Failure.noRequest }
        print("PASS: first-picture request with " + (videoFirst ? "late event channel" : "event channel first"))
    }

    static func main() throws {
        for verified in [false, true] {
            try test(videoFirst: true, verified: verified)
            try test(videoFirst: false, verified: verified)
        }
    }
}
