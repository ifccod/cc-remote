import AVFoundation

/// 麦克风直传：不碰真麦克风和真声音设备，用假的来源和假的写入口走完整条路。
@main struct MicrophoneTests {
    typealias Frame = MicPacket.Frame
    static func parse(_ d: Data) -> Frame? { d.withUnsafeBytes { MicPacket.parse($0) } }
    static func tone(_ count: Int, from: Int = 0) -> [Float] { (0..<count).map { 0.5 * sin(Float(($0 + from) % 480) * 2 * .pi * 440 / 48_000) } }
    static func rms(_ x: some Collection<Float>) -> Float { x.isEmpty ? 0 : (x.reduce(0) { $0 + $1 * $1 } / Float(x.count)).squareRoot() }
    static func spin(_ seconds: Double, until done: () -> Bool = { false }) {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end, !done() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }
    }

    static func packets() {
        let frame = Frame(sequence: 0xFFFE, first: true, payload: Data([1, 2, 3]))
        let data = MicPacket.encode(frame)!
        precondition(data == Data([0x0B, 0xFF, 0xFE, 1, 1, 2, 3]) && parse(data) == frame)
        precondition(MicPacket.encode(.init(sequence: 5, end: true)) == Data([0x0B, 0, 5, 2]) && parse(Data([0x0B, 0, 5, 2]))?.end == true)
        precondition(MicPacket.encode(.init(sequence: 1, payload: Data(count: 401))) == nil && MicPacket.encode(.init(sequence: 1)) == nil)
        for bad in [Data(), Data([0x0B]), Data([0x0B, 0, 1]), Data([0x0B, 0, 1, 0]), Data([0x0B, 0, 1, 2, 9]), Data([0x0A, 0, 1, 0, 9]),
                    Data([0x0B, 0, 1, 0]) + Data(count: 401)] { precondition(parse(bad) == nil, "不该接受 \(bad.count) 字节") }
    }

    static func opus() {
        let encoder = MicOpus(encoding: true)!, decoder = MicOpus(encoding: false)!
        var heard = [Float](), sizes = [Int]()
        for i in 0..<100 {
            let packet = tone(960, from: i * 960).withUnsafeBufferPointer { encoder.encode($0) }!
            sizes.append(packet.count)
            heard += decoder.decode(packet)!
        }
        let rate = sizes.reduce(0, +) * 8 / 2
        precondition(sizes.allSatisfy { (1...400).contains($0) } && (16_000...48_000).contains(rate), "码率 \(rate)")
        precondition(heard.count > 95 * 960 && abs(rms(heard[9_600...]) - 0.3536) < 0.03, "音量 \(rms(heard[9_600...]))")
        // 噪声最费码率，也不能超过一帧的上限。
        for _ in 0..<50 { precondition((0..<960).map { _ in Float.random(in: -1...1) }.withUnsafeBufferPointer { encoder.encode($0) } != nil) }
        // 乱造的包不能崩，也不能给出多于一帧的声音。
        var random = SystemRandomNumberGenerator()
        for _ in 0..<3_000 {
            let junk = Data((0..<Int.random(in: 1...400)).map { _ in UInt8.random(in: 0...255, using: &random) })
            let made = MicOpus(encoding: false)!.decode(junk)
            precondition((made?.count ?? 0) <= 960 && made?.contains { !(abs($0) <= 1) } != true)
        }
        print("Opus 单声道往返、\(rate / 1000) kbps、噪声不超长、乱造的包通过")
    }

    static func jitter() {
        func f(_ s: Int, first: Bool = false) -> Frame { .init(sequence: UInt16(truncatingIfNeeded: s), first: first, payload: Data([UInt8(truncatingIfNeeded: s)])) }
        func p(_ s: Int) -> MicJitter.Output { .packet(Data([UInt8(truncatingIfNeeded: s)])) }
        var j = MicJitter()
        // 攒够三帧才开始；第一帧晚到也能排回去；序号回绕。
        j.push(f(65_535)); j.push(f(65_534, first: true))
        precondition(j.pop(queued: 0) == .wait)
        j.push(f(65_536))
        precondition([j.pop(queued: 0), j.pop(queued: 0), j.pop(queued: 0)] == [p(65_534), p(65_535), p(65_536)])
        // 乱序：手上还有声音就等一下，等到了照顺序放。
        j.push(f(65_538))
        precondition(j.pop(queued: 960) == .wait)
        j.push(f(65_537))
        precondition(j.pop(queued: 960) == p(65_537) && j.pop(queued: 960) == p(65_538))
        // 丢包：快没了就补一帧静音，之后才到的不再放。
        j.push(f(65_540))
        precondition(j.pop(queued: 100) == .lost && j.pop(queued: 960) == p(65_540))
        j.push(f(65_539))
        precondition(j.isEmpty && j.pop(queued: 960) == .wait)
        // 断粮后重新攒三帧，中间丢的不再补静音。
        precondition(j.pop(queued: 0) == .wait)
        j.push(f(65_550)); j.push(f(65_551))
        precondition(j.pop(queued: 0) == .wait)
        j.push(f(65_552))
        precondition(j.pop(queued: 0) == p(65_550))
        // 积压超过 150 ms 就追到 60 ms 以内，追完接着放，不补静音。
        for s in 65_553...65_562 { j.push(f(s)) }
        precondition(j.pop(queued: 960) == p(65_561) && j.pop(queued: 1_920) == p(65_562))
        // 序号跳得很远是新的一段。
        for s in 100...102 { j.push(f(s)) }
        precondition(j.pop(queued: 0) == p(100))
        // 结束时不够三帧也放完。
        j = MicJitter(); j.push(f(7)); j.ended = true
        precondition(j.pop(queued: 0) == p(7) && j.isEmpty)
        print("麦克风报文、乱序、丢包、追赶、换段通过")
    }

    /// 假的写入口：像声音设备一样每 10 ms 取一次。
    final class Speaker: @unchecked Sendable {
        let queue = DispatchQueue(label: "speaker"); let lock = NSLock()
        private var samples = [Float](), openCount = 0, closeCount = 0, timer: DispatchSourceTimer?
        var frozen = false, broken = false
        var heard: [Float] { lock.withLock { samples } }
        var opened: Int { lock.withLock { openCount } }
        var closed: Int { lock.withLock { closeCount } }
        func reset() { lock.withLock { samples = [] } }
        func open(_ ring: MicRing) -> (() -> Void)? {
            if lock.withLock({ broken }) { return nil }
            lock.withLock { openCount += 1 }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .nanoseconds(0))
            timer.setEventHandler { [self] in
                if lock.withLock({ frozen }) { return }
                var out = [Float](repeating: 9, count: 480)
                ring.read(&out, 480)
                lock.withLock { samples += out }
            }
            timer.resume()
            return { [self] in timer.cancel(); lock.withLock { closeCount += 1 } }
        }
    }

    static func player() {
        let speaker = Speaker(), player = MicPlayer(open: speaker.open)
        let encoder = MicOpus(encoding: true)!
        var seq = UInt16(65_500), at = 0
        func give(_ d: Data) { d.withUnsafeBytes { player.receive($0) } }
        func speak(_ frames: Int, drop: Set<Int> = [], swap: Bool = false) {
            var later: Data?
            for i in 0..<frames {
                let payload = tone(960, from: at).withUnsafeBufferPointer { encoder.encode($0) }!
                at += 960
                let data = MicPacket.encode(.init(sequence: seq, first: i == 0, payload: payload))!
                seq &+= 1
                if swap, i % 5 == 3 { later = data } else if !drop.contains(i) { give(data); if let d = later { give(d); later = nil } }
                spin(0.02)
            }
        }
        func end() { give(MicPacket.encode(.init(sequence: seq, end: true))!); seq &+= 1 }
        // 乱造的报文不打开设备。
        for bad in [Data([0x0B]), Data([0x0B, 0, 1, 0]), Data(repeating: 0x0B, count: 9_000)] { give(bad) }
        spin(0.05)
        precondition(speaker.opened == 0)
        // 正常说话，序号中途回绕，有丢有乱。
        speak(60, drop: [20, 33], swap: true)
        let heard = speaker.heard
        let start = heard.firstIndex { abs($0) > 0.1 } ?? .max
        precondition(start < 9_600, "开头等太久：\(start) 个采样")
        precondition(rms(heard[(start + 960)...]) > 0.25, "声音不对：\(rms(heard[(start + 960)...]))")
        end(); spin(0.2)
        precondition(speaker.closed == 1, "结束后没有停")
        // 结束后才到的旧帧不能又响起来。
        give(MicPacket.encode(.init(sequence: seq &- 2, payload: Data([0xF8, 0xFF, 0xFE])))!)
        spin(0.05)
        precondition(speaker.opened == 1)
        // 开始帧和结束帧都丢了：照样能开始，300 毫秒没有声音就停。
        seq &+= 1
        for _ in 0..<10 {
            give(MicPacket.encode(.init(sequence: seq, payload: tone(960).withUnsafeBufferPointer { encoder.encode($0) }!))!)
            seq &+= 1; spin(0.02)
        }
        precondition(speaker.opened == 2 && speaker.closed == 1)
        spin(0.45)
        precondition(speaker.closed == 2, "没有新帧时没有停")
        // 灌水：每秒最多 60 帧，突发最多 32 帧。
        var rate = MicRate()
        precondition((0..<5_000).filter { _ in rate.allow(at: 100) }.count == 32)
        precondition((0..<5_000).filter { rate.allow(at: 100 + Double($0) / 1_000) }.count == 299, "限速不对")
        spin(1)
        for _ in 0..<5_000 { give(MicPacket.encode(.init(sequence: seq, payload: Data([0xF8, 0xFF, 0xFE])))!); seq &+= 1 }
        spin(0.6)
        precondition(speaker.closed == speaker.opened)
        // 设备停转：关掉，下一帧到了重新打开。
        spin(0.6)
        speaker.lock.withLock { speaker.frozen = true }
        let before = speaker.opened
        speak(45)
        precondition(speaker.opened > before + 1, "设备停转后没有重新打开")
        speaker.lock.withLock { speaker.frozen = false }
        end(); spin(0.4)
        // 打不开设备时一秒试一次，不会每帧都试。
        speaker.lock.withLock { speaker.broken = true }
        speak(10); end()
        speaker.lock.withLock { speaker.broken = false }
        let opened = speaker.opened
        speak(5)
        precondition(speaker.opened == opened)
        spin(1.1); speak(8)
        precondition(speaker.opened == opened + 1)
        // 会话断开：马上停，之后的一律不收。
        player.close(); spin(0.05)
        precondition(speaker.closed == speaker.opened)
        speak(10)
        precondition(speaker.opened == opened + 1 && speaker.closed == speaker.opened)
        // 没有调用 close 就释放，也要关掉设备。
        var orphan: MicPlayer? = MicPlayer(open: speaker.open)
        MicPacket.encode(.init(sequence: 1, first: true, payload: Data([0xF8, 0xFF, 0xFE])))!.withUnsafeBytes { orphan!.receive($0) }
        spin(0.05); orphan = nil; spin(0.05)
        precondition(speaker.closed == speaker.opened && speaker.opened == opened + 2)
        print("主机播放：乱序丢包、结束、超时、灌水、设备停转、断开和释放通过")
    }

    /// 假的麦克风：每 10 ms 写 480 个采样。
    final class Source: @unchecked Sendable {
        let lock = NSLock(); private var openCount = 0, closeCount = 0
        var mute = false, broken = false
        var opened: Int { lock.withLock { openCount } }
        var closed: Int { lock.withLock { closeCount } }
        func open(_ ring: MicRing) throws -> () -> Void {
            if lock.withLock({ broken }) { throw MicCapture.Problem(text: "坏的") }
            lock.withLock { openCount += 1 }
            var at = 0
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "source"))
            timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .nanoseconds(0))
            timer.setEventHandler { [self] in
                if lock.withLock({ mute }) { return }
                let x = tone(480, from: at); at += 480
                ring.write(x, 480)
            }
            timer.resume()
            return { [self] in timer.cancel(); lock.withLock { closeCount += 1 } }
        }
    }

    @MainActor static func microphone() {
        let voice = Source(), plain = Source(), lock = NSLock()
        var found = MicCapture.Devices(input: 1, output: 2), missing = false
        let mic = Microphone(capture: MicCapture(voice: voice.open, plain: plain.open, devices: {
            try lock.withLock { if missing { throw MicCapture.Problem(text: "没有") }; return found }
        }))
        var frames = [Frame](), errors = [String](), asked = 0, answer: (@Sendable (Bool) -> Void)?
        mic.onFrame = { frames.append(parse($0)!) }
        mic.onError = { errors.append($0) }
        mic.ask = { asked += 1; answer = $0 }
        // 没有 start：不问权限，不打开麦克风。
        spin(0.1)
        precondition(asked == 0 && voice.opened + plain.opened == 0)
        // 被拒绝：说明原因，不打开。
        mic.permission = { .denied }
        mic.start(); spin(0.05)
        precondition(errors.count == 1 && errors[0].contains("隐私与安全性") && !mic.active && voice.opened == 0)
        // 第一次使用：先问；回答之前已经停下就不打开。
        mic.permission = { .notDetermined }
        mic.start(); mic.start()
        precondition(asked == 1)
        mic.stop(); answer!(true); spin(0.05)
        precondition(voice.opened == 0 && frames.isEmpty, "已经停下却打开了麦克风")
        mic.start(); answer!(true); spin(0.4)
        precondition(voice.opened == 1 && plain.opened == 0 && frames.count >= 10, "收到 \(frames.count) 帧")
        precondition(frames[0].first && !frames.dropFirst().contains { $0.first || $0.end })
        precondition(zip(frames, frames.dropFirst()).allSatisfy { $1.sequence == $0.sequence &+ 1 })
        // 停下：当场发结束帧，之后一帧也不再发。
        mic.stop(); mic.stop()
        let count = frames.count
        precondition(frames.last!.end)
        spin(0.1)
        precondition(frames.count == count && voice.closed == 1)
        // 换麦克风、没声音了、回声消除打不开：都会自己恢复。
        mic.permission = { .authorized }
        mic.start(); spin(0.2)
        precondition(frames[count].first && frames[count].sequence == frames[count - 1].sequence &+ 1, "两段的序号要接上")
        lock.withLock { found.input = 9 }; spin(0.8)
        precondition(voice.opened == 3 && voice.closed == 2)
        voice.lock.withLock { voice.mute = true }; spin(1.8)
        precondition(voice.opened >= 4 && plain.opened == 0)
        voice.lock.withLock { voice.broken = true; voice.mute = false }; lock.withLock { found.input = 10 }; spin(0.8)
        precondition(plain.opened == 1 && errors.count == 1)
        // 拔掉：只提示一次，接回来继续传。
        lock.withLock { missing = true }; spin(2.5)
        precondition(errors.count == 2 && mic.active && plain.closed == plain.opened)
        lock.withLock { missing = false }
        let paused = frames.count
        spin(1.5)
        precondition(frames.count > paused && errors.count == 2)
        mic.stop(); spin(0.1)
        precondition(plain.closed == plain.opened && voice.closed == voice.opened)
        // 回声消除能打开却一直没有声音：改用普通采集。
        voice.lock.withLock { voice.broken = false; voice.mute = true }
        let before = plain.opened
        mic.start(); spin(4)
        precondition(plain.opened == before + 1, "一直没有声音时没有改用普通采集")
        mic.stop(); spin(0.1)
        print("控制端麦克风：权限、开始结束、换设备、拔掉、退回普通采集通过")
    }

    /// 从假麦克风一路走到假的写入口。
    @MainActor static func together() {
        let source = Source(), speaker = Speaker(), player = MicPlayer(open: speaker.open)
        let mic = Microphone(capture: MicCapture(voice: source.open, plain: source.open, devices: { .init(input: 1, output: 1) }))
        mic.permission = { .authorized }
        var i = 0
        mic.onFrame = { data in i += 1; if i % 25 != 0 { data.withUnsafeBytes { player.receive($0) } } }
        mic.start(); spin(2); mic.stop(); spin(0.3)
        let heard = speaker.heard, start = heard.firstIndex { abs($0) > 0.1 } ?? .max
        precondition(start < 9_600 && rms(heard[(start + 4_800)..<(heard.count - 9_600)]) > 0.28, "整条路不通")
        precondition(speaker.opened == 1 && speaker.closed == 1)
        print("从采集到写入口整条路通过，丢 4% 的包")
    }

    @MainActor static func main() {
        packets(); opus(); jitter(); player(); microphone(); together()
    }
}
