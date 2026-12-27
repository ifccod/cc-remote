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

    /// 等条件满足。机器忙时多等一会儿，到上限还不满足才算失败。
    static func wait(_ what: String, _ limit: Double = 15, line: UInt = #line, _ done: () -> Bool) {
        spin(limit, until: done)
        precondition(done(), what, line: line)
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

    struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// 用虚拟时钟放一段，和 MicPlayer 一样每 10 ms 补一次、设备每次取 512 个。delays 是每一帧在路上的毫秒数。
    static func play(_ jitter: inout MicJitter, _ delays: [Double]) -> (gaps: Int, lost: Int) {
        let arrive = delays.enumerated().map { Double($0.offset) * 20 + $0.element }
        let order = arrive.indices.sorted { (arrive[$0], $0) < (arrive[$1], $1) }
        let ring = MicRing(), frame = [Float](repeating: 0.1, count: 960)
        var out = [Float](repeating: 0, count: 512), next = 0, taken = 0.0, seen = 0
        for t in 0..<(delays.count * 20) {
            while next < order.count, arrive[order[next]] <= Double(t) {
                jitter.push(.init(sequence: UInt16(order[next]), first: order[next] == 0, payload: Data([1])))
                next += 1
            }
            if t % 10 == 0 {
                if ring.gaps.count != seen { seen = ring.gaps.count; jitter.deepen() }
                fill: while ring.count < 1_200 {
                    switch jitter.pop(queued: ring.count) {
                    case .wait: break fill
                    case .packet where jitter.excess && t % 1_000 < 200: jitter.excess = false // 每秒有 200 毫秒停顿
                    default: ring.write(frame, 960)
                    }
                }
            }
            while taken <= Double(t) { ring.read(&out, 512); taken += 512.0 / 48 }
        }
        let result = (ring.gaps.count, jitter.stats.lost)
        jitter = jitter.following()
        return result
    }

    /// 真机上量到的 Wi-Fi：平均 24、标准差 28、最长约 90 毫秒，不丢包。
    static func adapting() {
        var random = Random(state: 1)
        func calm(_ top: Double) -> [Double] { (0..<400).map { _ in .random(in: 5.6...top, using: &random) } }
        // 各包互不相干，会乱序。
        func scattered() -> [Double] { (0..<400).map { _ in Double.random(in: 0...1, using: &random) < 0.24 ? .random(in: 50...92, using: &random) : .random(in: 5.6...12, using: &random) } }
        // 网络停住一会儿，攒着的一起到。
        func bursts() -> [Double] {
            var made = [Double]()
            while made.count < 400 {
                guard Double.random(in: 0...1, using: &random) < 0.1 else { made.append(.random(in: 5.6...12, using: &random)); continue }
                var late = Double.random(in: 50...92, using: &random)
                while late > 5.6 { made.append(late); late -= 20 }
            }
            return Array(made.prefix(400))
        }
        for (name, make) in [("乱序", scattered), ("成串", bursts)] {
            var first = 0, later = 0
            for _ in 0..<20 {
                var jitter = MicJitter()
                for part in 0..<10 {
                    let result = play(&jitter, make()), bad = result.gaps + result.lost
                    if part == 0 { first += bad } else if part >= 6 { later += bad }
                }
                precondition((4...7).contains(jitter.target), "\(name)：没有加深，或超过上限")
                // 网络好了，十几秒减一档，减回 60 毫秒；期间不断。
                for _ in 0..<12 { precondition(play(&jitter, calm(10)) == (0, 0), "\(name)：减回来时断了") }
                precondition(jitter.target == MicJitter.start, "\(name)：网络好了却没有减回来，还是 \(jitter.target)")
            }
            // 后面共 80 段，平均每两段不到一处；固定 60 毫秒时，乱序每段约 35 处，成串约 3 处。
            precondition(first >= 20 && later <= 40, "\(name)：20 次里，第一段断 \(first) 处，第 7～10 段断 \(later) 处")
        }
        // 平稳和 0～25 毫秒的抖动，不加深也不断。
        var jitter = MicJitter()
        for top in [10.0, 25] { for _ in 0..<10 { precondition(play(&jitter, calm(top)) == (0, 0) && jitter.target == MicJitter.start) } }
        // 真丢包不该越攒越深。
        for part in 0..<10 {
            var ring = 0
            for s in 0..<400 {
                if s % 20 != 7 { jitter.push(.init(sequence: UInt16(part * 400 + s), payload: Data([1]))) }
                while ring < 1_200, jitter.pop(queued: ring) != .wait { ring += 960 }
                ring = max(0, ring - 960)
            }
        }
        precondition(jitter.target == MicJitter.start && jitter.stats.lost > 150, "丢包时不该加深")
        // 缺一帧时，后面来得再多也等到快放空；说完以后才到的旧帧不算迟到。
        jitter = MicJitter()
        func give(_ s: UInt16) { jitter.push(.init(sequence: s, payload: Data([1]))) }
        for s in [0, 1, 2, 4, 5, 6, 7] as [UInt16] { give(s) }
        for _ in 0..<3 { precondition(jitter.pop(queued: 0) != .wait) }
        precondition(jitter.pop(queued: 960) == .wait && jitter.pop(queued: 480) == .lost)
        jitter.ended = true
        for _ in 0..<5 { give(3) }
        precondition(jitter.stats.late == 0 && jitter.target == MicJitter.start)
        // 最多加深到 140 毫秒。
        for _ in 0..<20 { jitter.deepen() }
        precondition(jitter.target == 7)
        // 断粮要数对：开头没声音和最后放完都不算。
        let ring = MicRing(), sound = [Float](repeating: 0.1, count: 960)
        var out = [Float](repeating: 0, count: 480)
        ring.read(&out, 480)
        ring.write(sound, 700)
        ring.read(&out, 480); ring.read(&out, 480); ring.read(&out, 480)
        precondition(ring.gaps == (0, 0))
        ring.write(sound, 960)
        ring.read(&out, 480)
        precondition(ring.gaps == (1, 260 + 480))
        ring.read(&out, 480); ring.read(&out, 480)
        precondition(ring.gaps == (1, 740))
        // 音量：-6 dB 的正弦有效值是 -9 dB；停顿要认得出来，一直一样响就没有停顿。
        var level = MicLevel()
        for i in 0..<20 { precondition(!level.add(tone(960, from: i * 960))) }
        precondition(level.text == "音量平均 -9 dB，峰值 -6 dB，全零 0 帧" && level.add([Float](repeating: 0, count: 960)) && level.zeros == 1, level.text)
        precondition(MicLevel().text == "音量平均 无声，峰值 无声，全零 0 帧")
        print("自适应缓冲：两种真机抖动下加深、平稳后减回、丢包不加深，断粮和音量统计通过")
    }

    final class Lines: @unchecked Sendable {
        private let lock = NSLock(); private var lines = [String]()
        var all: [String] { lock.withLock { lines } }
        func add(_ text: String) { lock.withLock { lines.append(text) } }
    }

    /// 假的写入口：像声音设备一样每 10 ms 取一次，机器忙时按时钟补上。
    final class Speaker: @unchecked Sendable {
        let queue = DispatchQueue(label: "speaker"); let lock = NSLock()
        private var samples = [Float](), openCount = 0, closeCount = 0, tryCount = 0
        var frozen = false, broken = false
        var heard: [Float] { lock.withLock { samples } }
        var opened: Int { lock.withLock { openCount } }
        var closed: Int { lock.withLock { closeCount } }
        var tried: Int { lock.withLock { tryCount } }
        func open(_ ring: MicRing) -> (() -> Void)? {
            if lock.withLock({ tryCount += 1; return broken }) { return nil }
            lock.withLock { openCount += 1 }
            let start = ProcessInfo.processInfo.systemUptime
            var turn = 0.0
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .nanoseconds(0))
            timer.setEventHandler { [self] in
                while turn * 0.01 <= ProcessInfo.processInfo.systemUptime - start {
                    turn += 1
                    if lock.withLock({ frozen }) { continue }
                    var out = [Float](repeating: 9, count: 480)
                    ring.read(&out, 480)
                    lock.withLock { samples += out }
                }
            }
            timer.resume()
            return { [self] in timer.cancel(); lock.withLock { closeCount += 1 } }
        }
    }

    static func player() {
        let speaker = Speaker(), lines = Lines(), player = MicPlayer(open: speaker.open, log: lines.add)
        let encoder = MicOpus(encoding: true)!
        var seq = UInt16(65_500), at = 0
        func give(_ d: Data) { d.withUnsafeBytes { player.receive($0) } }
        func speak(_ frames: Int, drop: Set<Int> = [], swap: Bool = false) {
            var later: Data?
            let start = ProcessInfo.processInfo.systemUptime
            for i in 0..<frames {
                let payload = tone(960, from: at).withUnsafeBufferPointer { encoder.encode($0) }!
                at += 960
                let data = MicPacket.encode(.init(sequence: seq, first: i == 0, payload: payload))!
                seq &+= 1
                if swap, i % 5 == 3 { later = data } else if !drop.contains(i) { give(data); if let d = later { give(d); later = nil } }
                spin(start + Double(i + 1) * 0.02 - ProcessInfo.processInfo.systemUptime)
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
        // 一直有旧帧到，300 毫秒的超时就不会触发，能停下只能是因为结束帧；旧帧也不能让它又响起来。
        end()
        let old = MicPacket.encode(.init(sequence: seq &- 2, payload: Data([0xF8, 0xFF, 0xFE])))!
        wait("结束后没有停", 0.9) { give(old); return speaker.closed == 1 }
        give(old); spin(0.05)
        precondition(speaker.opened == 1)
        // 60 帧里丢了两帧，之后还有重复的旧帧。每段只写一行，只有统计。
        let got = Int(lines.all[0].components(separatedBy: "收到 ")[1].prefix { $0.isNumber })!
        precondition(lines.all.count == 1 && lines.all[0].contains("停止原因：说完") && got >= 58
            && lines.all[0].contains("音量平均 -9 dB"), "\(lines.all)")
        // 开始帧和结束帧都丢了：照样能开始，300 毫秒没有声音就停。
        seq &+= 1
        wait("开始帧丢了就不出声") {
            give(MicPacket.encode(.init(sequence: seq, payload: tone(960).withUnsafeBufferPointer { encoder.encode($0) }!))!)
            seq &+= 1; spin(0.02)
            return speaker.opened == 2
        }
        precondition(speaker.closed == 1)
        wait("没有新帧时没有停") { speaker.closed == 2 && lines.all.count == 2 }
        precondition(lines.all[1].contains("停止原因：300 毫秒没有新帧"), "\(lines.all)")
        // 说到一半断几次粮：缓冲加深，下一段接着用。
        speak(10)
        for _ in 0..<5 { spin(0.15); speak(10) }
        end(); wait("结束后没有停") { lines.all.count == 3 }
        speak(10); end(); wait("结束后没有停") { lines.all.count == 4 }
        let depth = lines.all[2...3].map { Int($0.components(separatedBy: "缓冲目标 ")[1].prefix { $0.isNumber })! }
        precondition(depth[0] >= 120 && depth[1] >= depth[0], "\(lines.all[2...3])")
        let before = speaker.opened
        // 灌水：每秒最多 60 帧，突发最多 32 帧。
        var rate = MicRate()
        precondition((0..<5_000).filter { _ in rate.allow(at: 100) }.count == 32)
        precondition((0..<5_000).filter { rate.allow(at: 100 + Double($0) / 1_000) }.count == 299, "限速不对")
        spin(1)
        for _ in 0..<5_000 { give(MicPacket.encode(.init(sequence: seq, payload: Data([0xF8, 0xFF, 0xFE])))!); seq &+= 1 }
        wait("灌水后没有恢复") { speaker.opened == before + 1 && speaker.closed == before + 1 }
        // 设备停转：关掉，下一帧到了重新打开。
        speaker.lock.withLock { speaker.frozen = true }
        wait("设备停转后没有重新打开") { speak(5); return speaker.opened > before + 2 }
        precondition(lines.all.contains { $0.contains("停止原因：声音设备停了") })
        speaker.lock.withLock { speaker.frozen = false }
        end(); wait("结束后没有停") { speaker.closed == speaker.opened }
        // 打不开设备时一秒试一次，不会每帧都试。
        speaker.lock.withLock { speaker.broken = true }
        let opened = speaker.opened, tried = speaker.tried, since = ProcessInfo.processInfo.systemUptime
        speak(70)
        let tries = speaker.tried - tried
        precondition(tries >= 2 && Double(tries) <= ProcessInfo.processInfo.systemUptime - since + 1, "试了 \(tries) 次")
        speaker.lock.withLock { speaker.broken = false }
        wait("设备好了却没有重新打开") { speak(5); return speaker.opened == opened + 1 }
        // 会话断开：马上停，之后的一律不收。
        player.close(); wait("断开后没有停") { speaker.closed == speaker.opened && lines.all.last!.contains("停止原因：断开") }
        precondition(lines.all.count == speaker.opened)
        speak(10)
        precondition(speaker.opened == opened + 1 && speaker.closed == speaker.opened)
        // 没有调用 close 就释放，也要关掉设备。
        var orphan: MicPlayer? = MicPlayer(open: speaker.open)
        MicPacket.encode(.init(sequence: 1, first: true, payload: Data([0xF8, 0xFF, 0xFE])))!.withUnsafeBytes { orphan!.receive($0) }
        wait("没有打开") { speaker.opened == opened + 2 }
        orphan = nil; wait("释放后没有关设备") { speaker.closed == speaker.opened }
        print("主机播放：乱序丢包、结束、超时、灌水、设备停转、断开和释放通过")
    }

    /// 假的麦克风：每 10 ms 写 480 个采样，机器忙时按时钟补上。
    final class Source: @unchecked Sendable {
        let lock = NSLock(); private var openCount = 0, closeCount = 0
        var mute = false, broken = false
        var opened: Int { lock.withLock { openCount } }
        var closed: Int { lock.withLock { closeCount } }
        func open(_ ring: MicRing) throws -> () -> Void {
            if lock.withLock({ broken }) { throw MicCapture.Problem(text: "坏的") }
            lock.withLock { openCount += 1 }
            let start = ProcessInfo.processInfo.systemUptime
            var at = 0
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "source"))
            timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .nanoseconds(0))
            timer.setEventHandler { [self] in
                while Double(at) / 48_000 <= ProcessInfo.processInfo.systemUptime - start {
                    let x = tone(480, from: at); at += 480
                    if !lock.withLock({ mute }) { ring.write(x, 480) }
                }
            }
            timer.resume()
            return { [self] in
                timer.cancel()
                lock.withLock { closeCount += 1 }
                // 真设备关掉以后也可能还迟到一小段。
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { ring.write(tone(480), 480) }
            }
        }
    }

    @MainActor static func microphone() {
        let voice = Source(), plain = Source(), lock = NSLock(), lines = Lines()
        var found = MicCapture.Devices(input: 1, output: 2), missing = false
        let mic = Microphone(capture: MicCapture(voice: voice.open, plain: plain.open, devices: {
            try lock.withLock { if missing { throw MicCapture.Problem(text: "没有") }; return found }
        }, log: lines.add))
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
        mic.start(); answer!(true); wait("没有收到声音") { frames.count >= 10 }
        precondition(voice.opened == 1 && plain.opened == 0)
        precondition(frames[0].first && !frames.dropFirst().contains { $0.first || $0.end })
        precondition(zip(frames, frames.dropFirst()).allSatisfy { $1.sequence == $0.sequence &+ 1 })
        // 停下：当场发结束帧，之后一帧也不再发。
        Thread.sleep(forTimeInterval: 0.1) // 主线程忙，攒下几帧还没送出
        mic.stop(); mic.stop()
        let count = frames.count
        precondition(frames.last!.end)
        wait("停下后没有关麦克风") { voice.closed == 1 }
        spin(0.1)
        precondition(frames.count == count)
        precondition(lines.all.count == 1 && lines.all[0].contains("回声消除，打开 1 次") && !lines.all[0].contains("发出 0 帧") && lines.all[0].contains("峰值 -6 dB"), "\(lines.all)")
        // 换麦克风、没声音了、回声消除打不开：都会自己恢复。
        mic.permission = { .authorized }
        mic.start(); wait("第二次没有声音") { frames.count > count + 3 }
        precondition(frames[count].first && frames[count].sequence == frames[count - 1].sequence &+ 1, "两段的序号要接上")
        lock.withLock { found.input = 9 }
        wait("换了麦克风没有重开") { voice.opened == 3 && voice.closed == 2 }
        let changed = frames.count
        wait("换了麦克风没有声音") { frames.count > changed + 3 }
        voice.lock.withLock { voice.mute = true }
        wait("没声音了没有重开") { voice.opened == 4 }
        precondition(plain.opened == 0)
        voice.lock.withLock { voice.broken = true; voice.mute = false }; lock.withLock { found.input = 10 }
        wait("回声消除打不开时没有改用普通采集") { plain.opened == 1 }
        precondition(errors.count == 1)
        // 拔掉：只提示一次，接回来继续传。
        lock.withLock { missing = true }
        wait("拔掉后没有提示或没有关") { errors.count == 2 && plain.closed == plain.opened }
        spin(2.5) // 这段时间会重试两次以上
        precondition(errors.count == 2 && mic.active)
        lock.withLock { missing = false }
        let paused = frames.count
        wait("接回来没有继续") { frames.count > paused }
        precondition(errors.count == 2)
        mic.stop(); wait("停下后没有关麦克风") { plain.closed == plain.opened && voice.closed == voice.opened }
        // 回声消除能打开却一直没有声音：改用普通采集。
        voice.lock.withLock { voice.broken = false; voice.mute = true }
        let before = plain.opened
        mic.start(); wait("一直没有声音时没有改用普通采集") { plain.opened == before + 1 }
        mic.stop(); wait("没有写统计") { lines.all.last!.contains("普通采集，打开 2 次") }
        print("控制端麦克风：权限、开始结束、换设备、拔掉、退回普通采集通过")
    }

    /// 从假麦克风一路走到假的写入口。
    @MainActor static func together() {
        let source = Source(), speaker = Speaker(), player = MicPlayer(open: speaker.open)
        let mic = Microphone(capture: MicCapture(voice: source.open, plain: source.open, devices: { .init(input: 1, output: 1) }))
        mic.permission = { .authorized }
        var i = 0
        mic.onFrame = { data in i += 1; if i % 25 != 0 { data.withUnsafeBytes { player.receive($0) } } }
        mic.start(); wait("整条路不通") { speaker.heard.count > 96_000 }
        mic.stop(); wait("停下后主机没有停") { speaker.closed == 1 }
        let heard = speaker.heard, start = heard.firstIndex { abs($0) > 0.1 } ?? .max
        precondition(start < 9_600 && rms(heard[(start + 4_800)..<(heard.count - 9_600)]) > 0.28, "整条路不通")
        precondition(speaker.opened == 1)
        print("从采集到写入口整条路通过，丢 4% 的包")
    }

    @MainActor static func main() {
        packets(); opus(); jitter(); adapting(); player(); microphone(); together()
    }
}
