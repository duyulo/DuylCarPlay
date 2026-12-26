// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

/// 内存车机：走真实会话及编解帧，不连 USB，不使用设备身份。
private final class AudioTestLink: CarLifeLink {
    let channel: Int
    var pendingBytes = 0
    var stalled = false
    var frames: [CarLifeMessage] = []
    var ids: [Int] { frames.map(\.id) }
    init(_ channel: Int) { self.channel = channel }
    func write(_ data: Data) {
        var buffer = data
        let message = try! CarLifeFraming.take(from: &buffer, channel: channel)
        precondition(buffer.isEmpty)
        frames.append(message!)
    }
    func close() {}
}

@main
struct CarLifeAudioSmoke {
    static func main() throws {
        let session = CarLifeSession(peer: "test", width: 1280, height: 720, maxFPS: 30)
        let cmd = AudioTestLink(1), media = AudioTestLink(2), music = AudioTestLink(3), prompt = AudioTestLink(4), voice = AudioTestLink(5)
        for link in [cmd, media, music, prompt, voice, AudioTestLink(6)] { session.attach(link) }
        func receive(_ id: Int, _ payload: Data = Data(), channel: Int = 1) throws {
            try session.receive(CarLifeMessage(channel: channel, id: id, payload: payload))
        }
        try receive(98305, Data([8, 2, 16, 0]))
        try receive(98307)
        try receive(98343)
        try receive(98371)
        try receive(98311, CarLifeProtoWriter().number(1, 1280).number(2, 720).number(3, 30).data)
        try receive(98313)
        precondition(session.authenticated && cmd.ids.contains(65538) && cmd.ids.contains(65544))
        var now = 0.0
        var pending: [() -> Void] = []
        session.audioTime = { now }
        session.scheduleAfter = { _, body in pending.append(body) }
        var controls: [CarPlayControl] = []
        session.onControl = { controls.append($0) }
        func stream(_ name: String, _ channel: Int = 0, rate: Int = 48_000) -> CarLifeAudioStream {
            CarLifeAudioStream(type: name == "media" ? 102 : 100, audioType: name,
                               rate: rate, channels: 1, plan: 2, overrideChannel: channel)
        }
        let song = stream("media", rate: 44_100), call = stream("telephony"), other = stream("default", rate: 16_000)
        let siri = stream("speechrecognition")
        precondition(song.rate == 48_000 && song.channels == 2 && stream("alert").lane == .prompt)
        precondition(siri.lane == .voice && other.role == .other && stream("telephony", 4).lane == .prompt)
        let packet = Data(repeating: 1, count: 4000)
        session.audio(.started(song))
        session.audio(.pcm(song, packet, peak: 0))
        session.audio(.pcm(call, Data(count: 40), peak: 32))
        precondition(music.ids == [196609, 196614] && voice.ids == [327682, 327683])
        session.audio(.pcm(call, packet, peak: 257))
        precondition(voice.ids == [327682, 327683, 327683, 327683])
        let format = try CarLifeProto(parsing: voice.frames[0].payload)
        precondition(format.number(1) == 48_000 && format.number(2) == 1 && format.number(3) == 16)
        precondition(voice.frames[1].payload.count == 40 && voice.frames[2].payload.count == 3840 && voice.frames[3].payload.count == 160)
        session.audio(.pcm(other, Data(count: 40), peak: 0))
        precondition(prompt.ids == [262145, 262147])
        session.audio(.pcm(siri, packet, peak: 257))
        session.audio(.ended(siri))
        session.audio(.pcm(other, packet, peak: 257))
        precondition(prompt.ids == [262145, 262147, 262147, 262147, 262147, 262147])
        now = 0.8
        session.audio(.pcm(other, Data(count: 2), peak: 0))
        precondition(prompt.ids.last == 262146 && voice.frames.count == 4)
        let padded = prompt.frames.filter { $0.id == 262147 }.reduce(0) { $0 + $1.payload.count }
        precondition(padded == 16_384 && music.frames.count == 2)
        now = 1.9
        session.audio(.pcm(call, Data(count: 2), peak: 0))
        precondition(voice.ids.last == 327683)
        now = 2
        pending.removeFirst()()
        precondition(voice.ids.last == 327684)
        session.audio(.pcm(call, packet, peak: 257))
        session.audio(.ended(call))
        let replacement = stream("telephony", rate: 16_000)
        session.audio(.pcm(replacement, packet, peak: 257))
        session.audio(.ended(call))
        now = 3
        pending.removeFirst()()
        pending.removeFirst()()
        precondition(voice.ids.last == 327683)
        session.audio(.ended(replacement))
        precondition(voice.ids.filter { $0 == 327684 }.count == 3)

        var micFrames = 0
        session.onCarMicPCM = { _, _, _ in micFrames += 1 }
        for id in [327682, 327683, 327684, 1234, 360449] { try receive(id, packet, channel: 5) }
        try receive(360449, packet)
        try receive(360449, Data([1]), channel: 5)
        precondition(micFrames == 1)
        session.setCarMicOpen(true, isCall: true)
        session.setCarMicOpen(false, isCall: true)
        precondition(cmd.ids.contains(65571) && cmd.ids.last == 65574)
        let modules = try CarLifeProto(parsing: cmd.frames.last!.payload).messages(2)
        precondition(modules.contains { $0.number(1) == 4 && $0.number(2) == 0 })

        now = 10
        try receive(98344, Data([8, 4, 16, 0]))
        precondition(controls.isEmpty)
        for _ in 0..<2 { try receive(98344, Data([8, 3, 16, 0])) }
        session.audio(.pcm(song, packet, peak: 0))
        precondition(controls == [.pause] && music.ids == [196609, 196614, 196610])
        try receive(98344, Data([8, 3, 16, 1]))
        session.audio(.pcm(song, packet, peak: 0))
        precondition(music.ids.suffix(2) == [196609, 196614] && controls == [.pause, .play])
        let manual = stream("telephony", 3)
        session.audio(.pcm(manual, packet, peak: 257))
        session.audio(.ended(song))
        precondition(music.ids.suffix(3) == [196610, 196609, 196614])
        session.audio(.ended(manual))
        precondition(music.ids.last == 196610)
        session.audio(.pcm(song, packet, peak: 0))
        try receive(98344, Data([8, 3, 16, 0]))
        try receive(425992, Data([8, 31]), channel: 6)
        session.audio(.pcm(song, packet, peak: 0))
        try receive(425992, Data([8, 31]), channel: 6)
        precondition(controls == [.pause, .play, .pause, .play])
        try receive(98344, Data([8, 3, 16, 0]))
        session.audio(.ended(song))
        let next = stream("media")
        session.audio(.started(next))
        session.audio(.pcm(next, packet, peak: 0))
        precondition(music.ids.suffix(2) == [196609, 196614])
        session.close(reason: "测试结束")
        precondition(music.ids.last == 196610)
        try testPhoneNotices()
        testProjectionRecovery()
        try testWiredCall()
        try testProbe(wired: false)
        try testProbe(wired: true)
        print("PASS: CarLife handshake, role lanes, PCM, silence, teardown, mic, VR, focus, manual ch3/ch4")
    }

    /// 校验车机真正收到的指令和模块载荷。来电可以早于 USB 就绪和音频建流。
    static func testPhoneNotices() throws {
        let session = CarLifeSession(peer: "phone", width: 1280, height: 720, maxFPS: 30, wired: true)
        let cmd = AudioTestLink(1), prompt = AudioTestLink(4)
        for link in [cmd, AudioTestLink(2), AudioTestLink(3), prompt, AudioTestLink(5), AudioTestLink(6)] {
            session.attach(link)
        }
        var keys: [CarPlayControl] = []
        session.onControl = { keys.append($0) }
        session.setPhoneState(.incoming)
        precondition(cmd.frames.isEmpty)
        try session.receive(CarLifeMessage(channel: 1, id: 98305, payload: Data([8, 2, 16, 0])))
        try session.receive(CarLifeMessage(channel: 1, id: 98307, payload: Data()))
        precondition(!cmd.ids.contains(65559))
        let start = cmd.frames.count
        try session.receive(CarLifeMessage(channel: 1, id: 98313, payload: Data()))
        session.setPhoneState(.incoming)
        precondition(Array(cmd.ids.dropFirst(start)) == [65559, 65574])
        try session.receive(CarLifeMessage(channel: 1, id: 0x26, payload: Data()))
        let modules = try CarLifeProto(parsing: cmd.frames.last!.payload).messages(2)
        precondition(modules.contains { $0.number(1) == 1 && $0.number(2) == 1 })
        let other = CarLifeAudioStream(type: 101, audioType: "default", rate: 48_000, channels: 1,
                                       plan: 2, overrideChannel: 0, wired: true)
        let alert = CarLifeAudioStream(type: 100, audioType: "alert", rate: 48_000, channels: 1,
                                       plan: 2, overrideChannel: 0, wired: true)
        session.audio(.pcm(other, Data(count: 80), peak: 0))
        session.audio(.pcm(alert, Data([1, 0]), peak: 1))
        precondition(prompt.frames.last?.payload == Data([1, 0]))
        session.audio(.ended(alert))
        try session.receive(CarLifeMessage(channel: 6, id: 425992, payload: Data([8, 2])))
        session.setPhoneState(.connected)
        session.setPhoneState(.connected)
        try session.receive(CarLifeMessage(channel: 6, id: 425992, payload: Data([8, 3])))
        // 用户实车确认 Duyl 的方向盘有效；保留原按键、媒体及电话切换行为。
        for code: UInt8 in [14, 15, 16, 20, 21, 22, 33, 17, 18] {
            try session.receive(CarLifeMessage(channel: 6, id: 425992, payload: Data([8, code])))
        }
        precondition(keys == [.hookSwitch, .hookSwitch, .back, .previous, .next, .select, .knobPrevious, .knobNext, .siri])
        session.setPhoneState(.idle)
        session.setPhoneState(.dialing)
        var now = 0.0
        session.audioTime = { now }
        let before = prompt.frames.count
        for i in 0..<150 {
            now = Double(i) / 50
            session.audio(.pcm(other, Data(count: 40), peak: 0))
        }
        session.audio(.pcm(other, Data([5, 0]), peak: 5))
        precondition(prompt.frames.dropFirst(before).filter { $0.id == 262145 }.count == 1)
        precondition(prompt.frames.last?.payload == Data([5, 0]))
        session.audio(.ended(other))
        session.setPhoneState(.connected)
        session.setPhoneState(.idle)
        let notices = Array(cmd.frames.dropFirst(start))
        precondition(notices.map(\.id) == [65559, 65574, 65574, 65574, 65558, 65574, 65563, 65574, 65557, 65574, 65574, 65558, 65574, 65563, 65574])
        precondition(notices.allSatisfy { $0.stamp == 3 })
        let states = notices.filter { $0.id == 65574 && $0.payload.count == 8 }.map(\.payload)
        precondition(states == [1, 3, 0, 2, 3, 0].map { Data([8, 1, 18, 4, 8, 1, 16, UInt8($0)]) })
        session.callTest(.inspect) { status in
            precondition(status.detail.contains("dialing 等待期非音乐下行写入 6002B"))
        }
        session.close(reason: "电话通知结束")
        print("PASS: wired incoming, dialing, connected, idle, keys, prompt priority, quiet ringback")
    }

    /*
    static func testPhoneNotificationFallback() throws {
        let session = CarLifeSession(peer: "legacy-phone", width: 1280, height: 720, maxFPS: 30, wired: true)
        let cmd = AudioTestLink(1)
        for link in [cmd, AudioTestLink(2), AudioTestLink(3), AudioTestLink(4), AudioTestLink(5), AudioTestLink(6)] { session.attach(link) }
        try session.receive(CarLifeMessage(channel: 1, id: 98305, payload: Data([8, 2, 16, 0])))
        try session.receive(CarLifeMessage(channel: 1, id: 98307, payload: Data()))
        try session.receive(CarLifeMessage(channel: 1, id: 98313, payload: Data()))
        try session.receive(CarLifeMessage(channel: 1, id: 0x26, payload: Data()))
        session.setPhoneActivity(true)
        let meter = CallUplinkMeter()
        let call = CarLifeAudioStream(type: 100, audioType: "telephony", rate: 48_000, channels: 1, plan: 2, overrideChannel: 0, uplink: meter, wired: true)
        session.audio(.started(call)); session.setPhoneActivity(true)
        precondition(cmd.ids == [65560, 65574] && cmd.frames.map(\.stamp) == [0, 3])
        session.setPhoneActivity(false); precondition(cmd.ids == [65560, 65574])
        session.audio(.ended(call)); precondition(cmd.ids == [65560, 65574, 65557, 65574])
        precondition(Array(cmd.frames.suffix(2)).map(\.stamp) == [3, 3]); session.close(reason: "无 CallKit 兜底结束")
        let callKit = CarLifeSession(peer: "callkit-phone", width: 1280, height: 720, maxFPS: 30, wired: true); let kitCmd = AudioTestLink(1)
        for link in [kitCmd, AudioTestLink(2), AudioTestLink(3), AudioTestLink(4), AudioTestLink(5), AudioTestLink(6)] { callKit.attach(link) }
        try callKit.receive(CarLifeMessage(channel: 1, id: 98305, payload: Data([8, 2, 16, 0]))); try callKit.receive(CarLifeMessage(channel: 1, id: 98307, payload: Data())); try callKit.receive(CarLifeMessage(channel: 1, id: 98313, payload: Data()))
        try callKit.receive(CarLifeMessage(channel: 1, id: 0x26, payload: Data()))
        callKit.setPhoneStateFromCallKit(.incoming); precondition(kitCmd.ids == [65559, 65574] && !kitCmd.ids.contains(65560)); callKit.close(reason: "CallKit 通知回归")
        print("PASS: no-CallKit 1.10.26 fallback, dedupe and CallKit 464 priority")
    }

    */
    static func testProjectionRecovery() {
        // 重放 08:50:59 的事件关闭。以事件和媒体数据为准，不以 USB 心跳判断投屏正常。
        let check = ProjectionRecovery.check
        precondition(check(2, false, false, false, false, false, false) == .reconnect)
        precondition(check(2, true, false, false, false, false, false) == .healthy)
        precondition(check(2, false, false, false, true, false, false) == .wait)
        precondition(check(10, false, false, true, true, false, false) == .reconnect)
        precondition(check(2, true, true, false, true, false, false) == .healthy)
        precondition(check(2, true, true, false, false, false, false) == .reconnect)
        precondition(check(420, false, false, false, false, true, true) == .wait)
        precondition(check(422, false, false, false, false, true, false) == .reconnect)
        print("PASS: channel loss, stalled projection, recovered feedback and live call protection")
    }

    /// 重放语音转电话、连续静音、停包、重开和挂断。实况读取不应发任何车机控制。
    static func testWiredCall() throws {
        let session = CarLifeSession(peer: "wired", width: 1280, height: 720, maxFPS: 30, wired: true)
        let cmd = AudioTestLink(1), music = AudioTestLink(3), voice = AudioTestLink(5)
        for link in [cmd, music, AudioTestLink(4), voice] { session.attach(link) }
        try session.receive(CarLifeMessage(channel: 1, id: 98305, payload: Data([8, 2, 16, 0])))
        try session.receive(CarLifeMessage(channel: 1, id: 98307, payload: Data()))
        precondition(session.authenticated)
        var now = 0.0
        var pending: [() -> Void] = []
        session.audioTime = { now }
        session.scheduleAfter = { _, work in pending.append(work) }
        let meter = CallUplinkMeter()
        let call = CarLifeAudioStream(type: 100, audioType: "telephony", rate: 48_000, channels: 1,
                                      plan: 2, overrideChannel: 0, uplink: meter, wired: true)
        let forced = CarLifeAudioStream(type: 100, audioType: "telephony", rate: 48_000, channels: 1,
                                        plan: 2, overrideChannel: 5, wired: true)
        let speech = CarLifeAudioStream(type: 100, audioType: "speechrecognition", rate: 24_000, channels: 1,
                                        plan: 2, overrideChannel: 0, wired: true)
        precondition(call.automaticWiredCall && call.lane == .music && call.channels == 2 && call.rate == 48_000)
        precondition(forced.lane == .voice && forced.channels == 1 && !forced.automaticWiredCall)
        precondition(speech.lane == .voice && speech.channels == 1 && speech.rate == 24_000)
        let start = cmd.frames.count
        session.audio(.started(speech))
        session.setCarMicOpen(true)
        session.audio(.ended(speech))
        session.audio(.started(call))
        session.setCarMicOpen(true, isCall: true)
        session.setCarMicOpen(true, isCall: true)
        // 1.11.11: telephony 建流重置 speech 遗留的 ch5 租约，先关再开。
        precondition(Array(cmd.ids.dropFirst(start)) == [65572, 65571, 65572] && cmd.frames.last?.stamp == 0)
        let silence = Data(count: 3840)
        for i in 0...500 {
            now = Double(i) / 50
            session.audio(.pcm(call, silence, peak: 0))
            if i > 0 && i % 100 == 0 { pending.removeFirst()() }
        }
        precondition(music.ids.filter { $0 == 196609 }.count == 1 && !music.ids.contains(196610))
        precondition(voice.frames.isEmpty && pending.count == 1)
        try session.receive(CarLifeMessage(channel: 5, id: 360449, payload: Data([0, 1])))
        meter.record(Data([1, 0]))
        meter.record(nil)
        session.callTest(.inspect) { status in
            precondition(status.observation.contains("ch3 48000Hz/2声道") && status.detail.contains("ch5 收到 1 帧"))
            precondition(status.detail.contains("有电平 1 包，补静音 1 包"))
        }
        precondition(!meter.testing && cmd.frames.count == start + 3 && music.ids.last == 196614)
        now = 12.1
        pending.removeFirst()()
        precondition(music.ids.last == 196610)
        session.setCarMicOpen(false, isCall: true, preserveCallState: true)
        session.setCarMicOpen(true, isCall: true, preserveCallState: true)
        session.audio(.pcm(call, silence, peak: 0))
        session.audio(.ended(call))
        session.setCarMicOpen(false, isCall: true)
        precondition(music.ids.suffix(3) == [196609, 196614, 196610])
        // 末尾 65574 为方案B通话收尾的 VR=0 模块表（1.11.11）。
        precondition(Array(cmd.ids.dropFirst(start)) == [65572, 65571, 65572, 65571, 65572, 65571, 65574])
        precondition(cmd.frames.dropFirst(start).filter { $0.id == 65572 || $0.id == 65571 }.allSatisfy { $0.stamp == 0 })
        session.callTest(.inspect) { status in
            precondition(status.prompt.contains("已结束") && status.detail.contains("有电平 1 包"))
        }
        // 电话关麦后，独立语音请求仍能重新开麦并连续接收 ch5，且不覆盖通话统计。
        let beforeSpeech = cmd.frames.count
        var received = 0
        session.onCarMicPCM = { _, channel, id in
            precondition(channel == 5 && id == 360449)
            received += 1
        }
        session.audio(.started(speech))
        session.setCarMicOpen(true)
        for _ in 0..<50 {
            try session.receive(CarLifeMessage(channel: 5, id: 360449, payload: Data([0, 1])))
        }
        session.audio(.ended(speech))
        session.setCarMicOpen(false)
        precondition(received == 50 && Array(cmd.ids.dropFirst(beforeSpeech)) == [65572, 65571])
        precondition(cmd.frames.dropFirst(beforeSpeech).allSatisfy { $0.stamp == 0 })
        session.callTest(.inspect) { status in precondition(status.detail.contains("ch5 收到 1 帧")) }
        session.close(reason: "日常通话结束")
        print("PASS: wired mic handover, type 0, stable ch3, ch5 capture, passive report, stall and teardown")
    }

    /// 用虚拟时钟跑完整通话，检查真实写出的帧、屏幕提示，以及取消后遗留的定时器。
    static func testProbe(wired: Bool) throws {
        let session = CarLifeSession(peer: "probe", width: 1280, height: 720, maxFPS: 30, wired: wired)
        let cmd = AudioTestLink(1), music = AudioTestLink(3), prompt = AudioTestLink(4), voice = AudioTestLink(5)
        for link in [cmd, music, prompt, voice] { session.attach(link) }
        try session.receive(CarLifeMessage(channel: 1, id: 98305, payload: Data([8, 2, 16, 0])))
        try session.receive(CarLifeMessage(channel: 1, id: 98307, payload: Data()))
        precondition(session.authenticated)
        var now = -12.0
        var scheduled: [(Double, () -> Void)] = []
        session.audioTime = { now }
        session.scheduleAfter = { delay, body in scheduled.append((now + delay, body)) }
        func advance(to target: Double) {
            while let i = scheduled.indices.min(by: { scheduled[$0].0 < scheduled[$1].0 }), scheduled[i].0 <= target {
                let (at, work) = scheduled.remove(at: i)
                now = at
                work()
            }
            now = target
        }
        var status = CallProbeStatus(prompt: "")
        func test(_ action: CallProbeAction) { session.callTest(action) { status = $0 } }
        test(.resetChecks)
        test(.check(.incomingVoiceRing, passed: false))
        precondition(status.manualChecks[CallProbeCheck.incomingVoiceRing.rawValue] == false)
        let speech = CarLifeAudioStream(type: 100, audioType: "speechrecognition", rate: 24_000, channels: 1, plan: 2, overrideChannel: 0)
        precondition(speech.speechGrace(wired: true, plan: 2, source: 0) == 3)
        precondition(speech.speechGrace(wired: false, plan: 2, source: 0) == 0)
        precondition(speech.speechGrace(wired: true, plan: 1, source: 0) == 0)
        precondition(speech.speechGrace(wired: true, plan: 2, source: 2) == 0)
        session.audio(.started(speech))
        test(.start)
        precondition(status.step == nil && status.prompt.contains("自动复查"))
        advance(to: -9)
        precondition(status.observation.contains("语音识别流") && status.detail.contains("24000Hz"))
        precondition(status.manualChecks[CallProbeCheck.incomingVoiceRing.rawValue] == false)
        session.audio(.ended(speech))
        let downOnly = CarLifeAudioStream(type: 100, audioType: "telephony", rate: 48_000, channels: 1, plan: 2, overrideChannel: 0)
        session.audio(.started(downOnly))
        test(.start)
        advance(to: -6)
        precondition(status.step == nil && status.observation.contains("没有上行计数器"))
        session.audio(.ended(downOnly))
        let meter = CallUplinkMeter()
        let call = CarLifeAudioStream(type: 100, audioType: "telephony", rate: 48_000, channels: 1,
                                      plan: 2, overrideChannel: 0, uplink: meter, wired: wired)
        session.audio(.started(call))
        precondition(call.speechGrace(wired: true, plan: 2, source: 0) == 0)
        test(.start)
        advance(to: -3)
        precondition(status.step == nil && status.observation.contains("开麦请求尚未生效"))
        test(.start)
        session.setCarMicOpen(true, isCall: true)
        advance(to: 0)
        precondition(status.step != nil && status.observation.isEmpty)
        let mono = Data([0x34, 0x12])
        let input = wired ? mono + mono : mono
        for (i, link) in [voice, music, prompt, voice, music, prompt].enumerated() {
            let base = Double(i * 9)
            let step = status.step!
            precondition(meter.testing && meter.needsFreshOpen == (i >= 3))
            precondition(status.prompt.contains("第\(i + 1)组") && status.prompt.contains("听车机"))
            let start = link.frames.count
            session.audio(.pcm(call, input, peak: 4660))
            precondition(link.frames.count == start)
            advance(to: base + 0.5)
            FileHandle.standardError.write(Data("probe wired=\(wired) group=\(i + 1) frames=\(link.frames.count) start=\(start)\n".utf8))
            let format = try CarLifeProto(parsing: link.frames[start].payload)
            let channels = link.channel == 5 ? 1 : 2
            precondition(format.number(1) == 48_000 && format.number(2) == Int64(channels))
            let cueBytes = link.frames.dropFirst(start + 1).reduce(0) { $0 + $1.payload.count }
            precondition(cueBytes == channels * 48_000)
            if i == 0 { test(.mark(step, .cue)) }
            meter.record(Data([0x01, 0x00]))
            advance(to: base + 2)
            precondition(status.prompt.contains("听对方"))
            session.audio(.pcm(call, input, peak: 4660))
            precondition(link.frames.last?.payload == (channels == 1 ? mono : mono + mono))
            if i == 1 { test(.mark(step, .voice)) }
            if i == 2 { test(.mark(step, .uplink)) }
            advance(to: base + 5.5)
            precondition(status.prompt.contains("请说"))
            try session.receive(CarLifeMessage(channel: 5, id: 360449, payload: mono))
            meter.record(Data([0x80, 0x00]))
            meter.record(nil)
            advance(to: base + 9)
            precondition(status.step == step && status.waitingForSubmit)
            test(.submit(step))
            if i + 1 < 6 {
                precondition(status.step != nil && !status.waitingForSubmit)
            }
        }
        let lines = status.report.components(separatedBy: "\n").filter { $0.contains("下行收包=") }
        precondition(status.step == nil && !meter.testing && !meter.needsFreshOpen && status.prompt.contains("挂断"))
        precondition(lines.count == 6 && lines.allSatisfy { $0.contains("下行收包=1 峰值=4660") &&
            $0.contains("车机麦帧=1 编码包=2 有电平包=2 峰值=32768 补静音=1") && $0.contains("报组时有电平=1/采集=1") })
        precondition(status.report.contains("人工场景检查：") &&
            status.report.contains("微信语音来电：车机铃声=异常") &&
            status.report.contains("微信视频来电：车机铃声=未记录"))
        precondition(lines[0].contains("提示音=听到") && lines[1].contains("人声=听到") && lines[2].contains("对方听到我=听到"))
        precondition(lines.filter { $0.contains("人声=听到") }.count == 1)
        precondition(cmd.frames.filter { $0.id == 65572 }.map(\.stamp) == (wired ? [0, 3, 0] : [3, 0, 3]))
        precondition(cmd.frames.filter { $0.id == 65571 }.map(\.stamp) == (wired ? [0, 3] : [3, 0]))
        session.audio(.pcm(call, input, peak: 4660))
        precondition((wired ? music : voice).frames.last?.payload == input)

        test(.check(.incomingVoiceRing, passed: true))
        precondition(status.report.contains("微信语音来电：车机铃声=正常"))

        test(.start)
        advance(to: 65)
        precondition(status.waitingForSubmit)
        test(.stop)
        if wired { precondition(cmd.frames.last?.id == 65572 && cmd.frames.last?.stamp == 0) }
        let count = voice.frames.count
        precondition(!meter.testing && status.report.contains("未完成") && voice.frames.count == count)
        test(.start)
        for _ in 0..<3 {
            let step = status.step!
            advance(to: now + 9)
            precondition(status.step == step && status.waitingForSubmit)
            test(.submit(step))
        }
        advance(to: now + 9)
        precondition(status.waitingForSubmit)
        precondition(meter.needsFreshOpen)
        session.audio(.ended(call))
        let commands = cmd.frames.count
        advance(to: 130)
        precondition(!meter.testing && meter.needsFreshOpen && status.report.contains("通话流结束"))
        test(.start)
        advance(to: 133)
        precondition(status.observation.contains("上一条电话流已结束"))
        test(.start)
        test(.stop)
        advance(to: 137)
        precondition(status.prompt.contains("自动复查") && !meter.testing)
        // 有线方案B通话收尾在 65571 后补 VR=0 模块表 65574（1.11.11）。
        precondition(cmd.frames.count == commands && cmd.frames.last?.id == (wired ? 65574 : 65571) && (wired || cmd.frames.last?.stamp == 0))
        test(.start)
        session.close(reason: "检测测试结束")
        advance(to: 141)
        precondition(status.observation.contains("等待期间车机连接结束") && !meter.testing)
        print("PASS: guided call probe, six groups, cue/voice, meter, restore, cancellation, early teardown")
    }
}
