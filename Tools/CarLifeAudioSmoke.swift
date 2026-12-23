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
        precondition(music.ids == [196609, 196614] && voice.frames.isEmpty)
        session.audio(.pcm(call, packet, peak: 257))
        precondition(voice.ids == [327682, 327683, 327683])
        let format = try CarLifeProto(parsing: voice.frames[0].payload)
        precondition(format.number(1) == 48_000 && format.number(2) == 1 && format.number(3) == 16)
        precondition(voice.frames[1].payload.count == 3840 && voice.frames[2].payload.count == 160)
        session.audio(.pcm(siri, packet, peak: 257))
        session.audio(.ended(siri))
        session.audio(.pcm(other, packet, peak: 257))
        precondition(prompt.ids == [262145, 262147, 262147, 262147, 262147])
        now = 0.8
        session.audio(.pcm(other, Data(count: 2), peak: 0))
        precondition(prompt.ids.last == 262146 && voice.frames.count == 3)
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

        try receive(98344, Data([8, 4, 16, 0]))
        precondition(controls.isEmpty)
        for _ in 0..<2 { try receive(98344, Data([8, 3, 16, 0])) }
        session.audio(.pcm(song, packet, peak: 0))
        precondition(controls == [.pause] && music.ids == [196609, 196614, 196610])
        try receive(98344, Data([8, 3, 16, 1]))
        session.audio(.pcm(song, packet, peak: 0))
        precondition(music.ids.suffix(2) == [196609, 196614] && controls == [.pause])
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
        precondition(controls == [.pause, .pause, .play])
        try receive(98344, Data([8, 3, 16, 0]))
        session.audio(.ended(song))
        let next = stream("media")
        session.audio(.started(next))
        session.audio(.pcm(next, packet, peak: 0))
        precondition(music.ids.suffix(2) == [196609, 196614])
        session.close(reason: "测试结束")
        precondition(music.ids.last == 196610)
        print("PASS: CarLife handshake, role lanes, PCM, silence, teardown, mic, VR, focus, manual ch3/ch4")
    }
}
