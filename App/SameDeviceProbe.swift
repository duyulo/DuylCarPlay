import Foundation

/// Main-queue session for the direct accessory transport.
final class SameDeviceProbe {
    private let transport = DirectAccessoryTransport()
    private var parser = IAP2Parser()
    private var generation = UUID()
    private var active = false
    private var linked = false
    private var authenticated = false
    private var identified = false
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var lastPayloadSequence: UInt8?
    private var session: UInt8 = 1
    private var identity: AccessoryIdentity?
    private var configuration: ReceiverConfiguration?
    private var messageBytes = Data()
    private var requested = false
    private var controlVerified = false
    private var receivedVideo = false
    private var expectsLocalControl = true
    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?
    /// Fired once identification is accepted (0x1D02); the wired head-unit
    /// session opens after this, mirroring Crelay ("iAP2 配对完成，现在
    /// 打开车机会话" / 2 s timeout opens anyway).
    var onIdentified: (() -> Void)?
    /// 1.9.2 dashboard info parsed from 0x5001/0x5201/0x5202.
    var onDashboardMedia: ((DashboardMediaInfo) -> Void)?
    var onDashboardNavi: ((DashboardNaviInfo) -> Void)?
    private var dashboardMedia = DashboardMediaInfo()
    private var dashboardNavi = DashboardNaviInfo()
    private var maneuvers: [Int: (type: Int, drivingSide: Int, afterRoad: String)] = [:]
    private var identificationLevel = AccessoryMessages.IdentificationExtension.messageLists
    private var oxIdentRejected = false // 1.6.4 B: fall back after 0x1D03

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true) {
        stop(); active = true; self.identity = identity; self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl
        let run = generation
        transport.onData = { [weak self] data in self?.receive(data) }
        do {
            // Use transport type 2 for a Wi-Fi accessory connection.
            try transport.start(withIdentifier: configuration.deviceID, transportType: 2)
            stage(CWL("已创建本机配件端点（传输类型 2），正在建立 iAP2"))
            try transport.send(IAP2Packet.presence)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    let syn = IAP2Packet(control: 0x80, sequence: self.sequence, acknowledgement: 0, session: 0,
                        payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
                    try self.transport.send(syn.encoded())
                } catch { self.finish(CWL("本机传输写入失败：{1}", [String(describing: error.localizedDescription)])) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, self.active, self.generation == run, !self.requested, !self.controlVerified else { return }
                // Older iPhones may finish identification before announcing CarPlay availability.
                // Keep the existing outer deadline and wait for the real availability notification.
                if self.linked && self.authenticated && self.identified { return }
                self.finish(CWL("会话启动超时（链路={1}，认证={2}，识别={3}）", [String(describing: self.linked), String(describing: self.authenticated), String(describing: self.identified)]))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                if self.receivedVideo { return }
                if !self.requested && !self.controlVerified {
                    self.finish(CWL("配件识别已完成，iPhone 尚未允许启动 CarPlay。"))
                } else if self.expectsLocalControl && !self.controlVerified {
                    self.finish(CWL("CarPlay 控制连接尚未通过验证，请检查 Wi-Fi 后重试。"))
                } else if self.expectsLocalControl {
                    if #available(iOS 17, *) { return }
                    self.finish(CWL("CarPlay 控制连接已通过验证，但 45 秒内未收到首帧。"))
                }
            }
        } catch { finish(CWL("本机传输失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    func stop() {
        active = false; generation = UUID(); transport.stop(); transport.onData = nil; parser = IAP2Parser()
        identity = nil; configuration = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0
        session = 1; lastPayloadSequence = nil; linked = false; authenticated = false; identified = false; requested = false; controlVerified = false; receivedVideo = false
        identificationLevel = .messageLists
        oxIdentRejected = false
        dashboardMedia = DashboardMediaInfo(); dashboardNavi = DashboardNaviInfo(); maneuvers = [:]
    }
    func didVerifyControl() {
        guard active, !controlVerified else { return }
        controlVerified = true
        stage(CWL("CarPlay 控制连接已验证，等待视频"))
    }
    func didReceiveVideo() {
        guard active else { return }
        receivedVideo = true
    }
    private func sendIdentification(_ configuration: ReceiverConfiguration) throws {
        let level = identificationLevel
        let sent = level.sentMessages.map { String(format: "%04X", $0) }.joined(separator: ",")
        let received = level.receivedMessages.map { String(format: "%04X", $0) }.joined(separator: ",")
        onLog?("idps_tx level=\(level.rawValue) sent6=[\(sent)] recv7=[\(received)]")
        if UserDefaults.standard.bool(forKey: "duylLayerOXIdent"), !oxIdentRejected {
            onLog?(CWL("OpenXPlay会话层：识别整表复刻（参数6/7全表+固定MAC+参数10/30，组结构未确证）"))
            try send(AccessoryMessages.identificationOpenXPlay(name: configuration.name, ssid: configuration.ssid))
        } else {
            try send(AccessoryMessages.identification(name: configuration.name, deviceID: configuration.deviceID, extension: level))
        }
    }
    private func requestSession(_ configuration: ReceiverConfiguration) throws {
        let wifi = try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
        try send(AccessoryMessages.startSession(address: configuration.address, port: configuration.port,
            deviceID: configuration.deviceID, wifi: wifi))
    }
    private func stage(_ message: String) { onLog?(message); onStage?(message) }
    private func finish(_ message: String) { onLog?(message); stop(); onFinished?(message) }
    private func ack() throws {
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement, session: 0).encoded())
    }
    private func send(_ message: IAP2Message) throws {
        sequence &+= 1
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
            session: session, payload: message.encoded()).encoded())
        onLog?(String(format: CWL("发送 iAP2 消息 0x%04X"), message.id))
    }
    private func receive(_ data: Data) {
        guard active else { return }
        do {
            for event in try parser.append(data) {
                switch event {
                case .presence: onLog?(CWL("本机 iOS 服务已响应 iAP2 在线探测"))
                case .packet(let packet):
                    acknowledgement = packet.sequence
                    if packet.control & 0x20 != 0 { throw ProtocolError.malformed(CWL("iOS 重置了 iAP2 链路")) }
                    if packet.control & 0x80 != 0 {
                        guard packet.payload.count >= 13 else { throw ProtocolError.malformed(CWL("iAP2 SYN 长度不足")) }
                        session = packet.payload[packet.payload.startIndex + 10]
                        linked = true; try ack(); stage(CWL("本机 iAP2 链路已连接，正在等待配件认证"))
                        continue
                    }
                    guard linked, packet.session == session, !packet.payload.isEmpty else { continue }
                    try ack()
                    if lastPayloadSequence == packet.sequence { continue }
                    lastPayloadSequence = packet.sequence
                    guard messageBytes.count + packet.payload.count <= 65535 else { throw ProtocolError.limitExceeded(CWL("iAP2 控制消息重组")) }
                    messageBytes.append(packet.payload)
                    while messageBytes.count >= 6 {
                        let count = Int(messageBytes[messageBytes.startIndex + 2]) * 256 + Int(messageBytes[messageBytes.startIndex + 3])
                        guard count >= 6 else { throw ProtocolError.malformed(CWL("控制消息长度")) }
                        guard messageBytes.count >= count else { break }
                        let message = try IAP2Message.parse(Data(messageBytes.prefix(count)))
                        messageBytes = Data(messageBytes.dropFirst(count))
                        try handle(message)
                        if !active { return }
                    }
                }
            }
        } catch { finish(CWL("本机配件会话失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    private func handle(_ message: IAP2Message) throws {
        guard let identity, let configuration else { return }
        onLog?(String(format: CWL("收到 iAP2 消息 0x%04X"), message.id))
        switch message.id {
        case 0xaa00:
            try send(IAP2Message(id: 0xaa01, parameters: [IAP2Parameter(id: 0, value: identity.certificateChain)]))
        case 0xaa02:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else { throw ProtocolError.malformed(CWL("缺少认证挑战")) }
            try send(IAP2Message(id: 0xaa03, parameters: [IAP2Parameter(id: 0, value: identity.sign(challenge: challenge))]))
        case 0xaa04: finish(CWL("iOS 拒绝了配件认证（0xAA04）"))
        case 0xaa05: authenticated = true; stage(CWL("iOS 已接受配件认证"))
        case 0x1d00: try sendIdentification(configuration)
        case 0x1d02:
            identified = true
            onLog?(CWL("识别档位 {1} 通过（{2}）", [String(describing: identificationLevel.rawValue), identificationLevel.label]))
            if identificationLevel == .basic {
                onLog?(CWL("本轮识别没声明 0x5000/0x5001/0x5200/0x52xx，跳过多媒体与路线引导订阅"))
            } else {
                // Declare interest in Now Playing / Route Guidance so iOS
                // treats this accessory as a media endpoint; without the
                // subscription the media HID keys may be ignored while
                // touch (same event channel) still works.
                // Subscriptions must name the fields wanted (void
                // parameters); empty requests may yield no updates.
                // NowPlaying: media group 0 {1 title, 4 duration,
                // 6 album, 12 artist}, playback group 1 {0 status,
                // 1 elapsed, 7 source app}. RouteGuidance:
                // {0 componentID, 1/2/3 update groups}.
                func voidGroup(_ id: UInt16, _ fields: [UInt16]) -> IAP2Parameter {
                    let body = fields.reduce(into: Data()) { $0.append((try? IAP2Parameter(id: $1, value: Data()).encoded()) ?? Data()) }
                    return IAP2Parameter(id: id, value: body)
                }
                try? send(IAP2Message(id: 0x5000, parameters: [voidGroup(0, [1, 4, 6, 12]), voidGroup(1, [0, 1, 7])]))
                try? send(IAP2Message(id: 0x5200, parameters: [
                    IAP2Parameter(id: 0, value: Data([0, 42])),
                    IAP2Parameter(id: 1, value: Data()), IAP2Parameter(id: 2, value: Data()),
                    IAP2Parameter(id: 3, value: Data())]))
                onLog?(CWL("已订阅 NowPlaying/RouteGuidance（带字段表）供仪表盘转发"))
            }
            stage(CWL("iOS 已接受配件识别，正在等待 CarPlay 可用通知"))
            onIdentified?()
        case 0x1d03:
            if UserDefaults.standard.bool(forKey: "duylLayerOXIdent"), !oxIdentRejected {
                oxIdentRejected = true
                onLog?(CWL("OpenXPlay识别整表被拒（0x1D03），回落我方识别表重发"))
                try sendIdentification(configuration)
                return
            }
            let rejected = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            if let lower = identificationLevel.nextLower {
                onLog?(CWL("iOS 拒绝了识别档位 {1}（0x1D03：{2}）；降一档到 {3} 重发 0x1D01",
                           [String(describing: identificationLevel.rawValue), rejected, String(describing: lower.rawValue)]))
                identificationLevel = lower
                try sendIdentification(configuration)
            } else {
                finish(CWL("iOS 拒绝了基础识别（0x1D03）：{1}", [String(describing: rejected)]))
            }
        case 0x5001: handleNowPlaying(message)
        case 0x5201: handleRouteGuidance(message)
        case 0x5202: handleManeuver(message)
        case 0x4300:
            guard authenticated, identified else { throw ProtocolError.malformed(CWL("认证或识别完成前收到 CarPlay 可用通知")) }
            for group in message.parameters {
                let nested = try IAP2Parameter.parse(group.value)
                if let value = nested.first(where: { $0.id == 0 })?.value.first {
                    onLog?(CWL("CarPlay 可用传输 {1}：{2}", [String(describing: group.id), String(describing: value)]))
                }
            }
            if controlVerified || (!expectsLocalControl && requested) { return }
            try requestSession(configuration)
            if !requested && expectsLocalControl {
                let run = generation
                for delay in [3.0, 6.0, 9.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, self.active, self.generation == run, !self.controlVerified else { return }
                        do { try self.requestSession(configuration) }
                        catch { self.finish(CWL("会话重试失败：{1}", [String(describing: error)])) }
                    }
                }
            }
            requested = true
            stage(expectsLocalControl
                ? CWL("已请求在 {1}:{2} 启动 CarPlay，会话正在等待 TCP 连接", [String(describing: configuration.address), String(describing: configuration.port)])
                : CWL("已向 {1}（{2}:{3}）请求 CarPlay。请保持此 App 运行并查看 iPad 画面。", [String(describing: configuration.name), String(describing: configuration.address), String(describing: configuration.port)]))
        default: onLog?(String(format: CWL("未处理的配件消息 0x%04X"), message.id))
        }
    }

    // MARK: Dashboard info (1.9.2)
    // iAP2 updates are incremental: omitted fields keep prior
    // values, explicit empty strings clear them.
    private func paramString(_ params: [IAP2Parameter], _ id: UInt16) -> String? {
        guard let value = params.first(where: { $0.id == id })?.value else { return nil }
        let bytes = value.prefix { $0 != 0 }
        return String(data: Data(bytes), encoding: .utf8)?.trimmingCharacters(in: .whitespaces)
    }
    private func paramUInt(_ params: [IAP2Parameter], _ id: UInt16) -> UInt64? {
        guard let value = params.first(where: { $0.id == id })?.value, !value.isEmpty else { return nil }
        return value.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
    private func paramGroup(_ params: [IAP2Parameter], _ id: UInt16) -> [IAP2Parameter] {
        guard let value = params.first(where: { $0.id == id })?.value else { return [] }
        return (try? IAP2Parameter.parse(value)) ?? []
    }
    private func handleNowPlaying(_ message: IAP2Message) {
        let media = paramGroup(message.parameters, 0)
        let playback = paramGroup(message.parameters, 1)
        var next = dashboardMedia
        if let v = paramString(media, 1) { next.song = v }
        if let v = paramString(media, 6) { next.album = v }
        if let v = paramString(media, 12) { next.artist = v }
        if let v = paramUInt(media, 4) { next.durationSeconds = Int(v / 1000) }
        if let v = paramString(playback, 7) { next.source = v }
        if let v = paramUInt(playback, 1) { next.elapsedSeconds = Int(v / 1000) }
        if let v = paramUInt(playback, 0) { next.playing = v == 1 }
        guard next != dashboardMedia else { return }
        dashboardMedia = next
        onLog?(CWL("仪表歌曲收到：{1} - {2} 专辑 {3} {4} 进度 {5}/{6}s",
                   [next.song.isEmpty ? CWL("无") : next.song, next.artist, next.album,
                    next.playing ? CWL("播放中") : CWL("暂停"),
                    String(next.elapsedSeconds), String(next.durationSeconds)]))
        onDashboardMedia?(next)
    }
    private func emitNavi() {
        onLog?(CWL("仪表导航收到：{1} 转向 {2} 路 {3} 距转向 {4}m 剩余 {5}m/{6}s",
                   [dashboardNavi.active ? CWL("引导中") : CWL("无路线/已结束"),
                    String(dashboardNavi.appleManeuverType), dashboardNavi.roadName,
                    String(dashboardNavi.distanceToManeuverMeters),
                    String(dashboardNavi.remainingMeters), String(dashboardNavi.remainingSeconds)]))
        onDashboardNavi?(dashboardNavi)
    }
    private func handleRouteGuidance(_ message: IAP2Message) {
        let params = message.parameters
        var next = dashboardNavi
        if let state = paramUInt(params, 1) {
            if state == 0 || state == 2 {
                // NoRouteSet / Arrived: clear the cluster.
                if dashboardNavi.active {
                    dashboardNavi = DashboardNaviInfo(); emitNavi()
                }
                return
            }
            next.active = true
        }
        // currentRoadNameVariants (3) may be a group of variants or
        // a plain string; take the first readable string either way.
        if let road = paramString(params, 3), !road.isEmpty,
           road.unicodeScalars.allSatisfy({ $0.value >= 0x20 }) {
            if next.roadName.isEmpty { next.roadName = road }
        } else {
            let variants = paramGroup(params, 3)
            if let road = variants.compactMap({ paramString([$0], $0.id) }).first(where: { !$0.isEmpty }),
               next.roadName.isEmpty { next.roadName = road }
        }
        if let v = paramUInt(params, 6) { next.remainingSeconds = Int(v) }
        if let v = paramUInt(params, 7) { next.remainingMeters = Int(v) }
        if let v = paramUInt(params, 10) { next.distanceToManeuverMeters = Int(v) }
        if let list = params.first(where: { $0.id == 13 })?.value, list.count >= 2 {
            let index = Int(list[list.startIndex]) << 8 | Int(list[list.startIndex + 1])
            next.active = true
            if let maneuver = maneuvers[index] {
                next.appleManeuverType = maneuver.type
                next.drivingSide = maneuver.drivingSide
                if !maneuver.afterRoad.isEmpty { next.roadName = maneuver.afterRoad }
            }
        }
        guard next != dashboardNavi else { return }
        dashboardNavi = next; emitNavi()
    }
    private func handleManeuver(_ message: IAP2Message) {
        let params = message.parameters
        guard let index = paramUInt(params, 1).map(Int.init),
              let type = paramUInt(params, 3).map(Int.init) else { return }
        let side = paramUInt(params, 8).map(Int.init) ?? 0
        var afterRoad = paramString(params, 4) ?? ""
        if afterRoad.isEmpty || !afterRoad.unicodeScalars.allSatisfy({ $0.value >= 0x20 }) {
            let variants = paramGroup(params, 4)
            afterRoad = variants.compactMap({ paramString([$0], $0.id) }).first(where: { !$0.isEmpty }) ?? ""
        }
        maneuvers[index] = (type, side, afterRoad)
        // If this is the maneuver the route update already points
        // at (or guidance is active and we had no type yet), emit.
        if dashboardNavi.active {
            var next = dashboardNavi
            next.appleManeuverType = type; next.drivingSide = side
            if !afterRoad.isEmpty { next.roadName = afterRoad }
            if next != dashboardNavi { dashboardNavi = next; emitNavi() }
        }
    }
}
