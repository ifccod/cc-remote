import AudioToolbox
import Foundation
import os

// 麦克风直传：控制端和主机共用。单声道、48 kHz、每帧 20 ms。

/// 报文：0x0B、序号（大端 16 位）、标志、Opus 数据。
enum MicPacket {
    static let feature = "mic"
    static let type: UInt8 = 0x0B
    static let samples = 960
    static let maxPayload = 400

    struct Frame: Equatable {
        let sequence: UInt16
        var first = false, end = false
        var payload = Data()
    }

    static func encode(_ frame: Frame) -> Data? {
        guard frame.end ? frame.payload.isEmpty : (1...maxPayload).contains(frame.payload.count) else { return nil }
        return Data([type, UInt8(frame.sequence >> 8), UInt8(frame.sequence & 255), (frame.first ? 1 : 0) | (frame.end ? 2 : 0)]) + frame.payload
    }

    static func parse(_ raw: UnsafeRawBufferPointer) -> Frame? {
        guard (4...4 + maxPayload).contains(raw.count), raw[0] == type else { return nil }
        let end = raw[3] & 2 != 0
        guard end == (raw.count == 4) else { return nil }
        return Frame(sequence: UInt16(raw[1]) << 8 | UInt16(raw[2]), first: raw[3] & 1 != 0, end: end, payload: Data(raw[4...]))
    }

    static func distance(_ a: UInt16, _ b: UInt16) -> Int { Int(Int16(bitPattern: a &- b)) }
}

/// 每秒最多 60 帧；网络卡一下会攒着一起到，所以允许突发 32 帧，和自研通道的积压上限一样。
struct MicRate {
    private var tokens = 32.0, last = 0.0

    mutating func allow(at now: Double) -> Bool {
        tokens = min(32, tokens + (now - last) * 60)
        last = now
        guard tokens >= 1 else { return false }
        tokens -= 1
        return true
    }
}

/// 声音线程和工作队列之间的采样缓冲。满了丢最旧的。锁内只有拷贝，不分配内存。
final class MicRing: @unchecked Sendable {
    static let capacity = 9_600 // 200 ms
    private let data = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private struct State {
        var start = 0, count = 0, written = 0, read = 0
        var begun = false, dry = false, pending = 0, gaps = 0, missing = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    init() { data.initialize(repeating: 0, count: Self.capacity) }
    deinit { data.deallocate() }

    var count: Int { state.withLock { $0.count } }
    /// 累计写入和取走的采样数，用来判断声音设备是不是停了。
    var written: Int { state.withLock { $0.written } }
    var taken: Int { state.withLock { $0.read } }
    /// 放到一半断粮的次数，和一共缺了多少采样。最后放完那一次不算。
    var gaps: (count: Int, samples: Int) { state.withLock { ($0.gaps, $0.missing) } }

    func write(_ source: UnsafePointer<Float>, _ count: Int) {
        let skip = max(0, count - Self.capacity)
        state.withLockUnchecked { s in
            for i in skip..<max(skip, count) {
                data[(s.start + s.count) % Self.capacity] = source[i]
                if s.count < Self.capacity { s.count += 1 } else { s.start = (s.start + 1) % Self.capacity }
            }
            s.written += count
        }
    }

    /// 不够的补静音。
    func read(_ target: UnsafeMutablePointer<Float>, _ count: Int) {
        state.withLockUnchecked { s in
            let ready = min(count, s.count)
            for i in 0..<ready { target[i] = data[(s.start + i) % Self.capacity] }
            for i in ready..<max(ready, count) { target[i] = 0 }
            s.start = (s.start + ready) % Self.capacity
            s.count -= ready
            s.read += ready
            if ready > 0 {
                if s.dry { (s.gaps, s.missing, s.pending) = (s.gaps + 1, s.missing + s.pending, 0) }
                (s.begun, s.dry) = (true, false)
            }
            if s.begun, ready < count { (s.dry, s.pending) = (true, s.pending + count - ready) }
        }
    }

}

/// 系统自带的 Opus。一次一帧：编码收 960 个采样，解码收一个包、给出采样。
final class MicOpus {
    private let converter: AudioConverterRef
    private let encoding: Bool
    private var output: [UInt8]
    private let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1) // 解码时描述输入，编码时接收输出
    private static let done = OSStatus(0x6E6F6D6F)
    private struct Feed {
        let bytes: UnsafeMutableRawPointer
        let packetSize: UInt32
        var packets: UInt32 // 还没交出去的
        var offset = 0
        let description: UnsafeMutablePointer<AudioStreamPacketDescription>
    }

    init?(encoding: Bool) {
        var pcm = Self.pcm
        var opus = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
                                               mFramesPerPacket: UInt32(MicPacket.samples), mBytesPerFrame: 0, mChannelsPerFrame: 1,
                                               mBitsPerChannel: 0, mReserved: 0)
        var made: AudioConverterRef?
        guard (encoding ? AudioConverterNew(&pcm, &opus, &made) : AudioConverterNew(&opus, &pcm, &made)) == noErr, let made else { return nil }
        converter = made
        self.encoding = encoding
        // 解码多留空间，好认出长度不对的包。
        output = [UInt8](repeating: 0, count: encoding ? 1_500 : 5_760 * 4)
        guard encoding else { return }
        // 单位是比特。设上限会重设码率，所以码率放在后面。
        let size = UInt32(MemoryLayout<UInt32>.size)
        var limit = UInt32(MicPacket.maxPayload * 8), rate = UInt32(32_000)
        AudioConverterSetProperty(made, kAudioCodecPropertyPacketSizeLimitForVBR, size, &limit)
        AudioConverterSetProperty(made, kAudioConverterEncodeBitRate, size, &rate)
    }

    deinit {
        AudioConverterDispose(converter)
        description.deallocate()
    }

    static let pcm = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4, mFramesPerPacket: 1,
        mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)

    private func convert(_ input: UnsafeRawBufferPointer) -> Int? {
        guard let base = input.baseAddress, input.count > 0 else { return nil }
        let size = UInt32(input.count)
        var feed = Feed(bytes: UnsafeMutableRawPointer(mutating: base), packetSize: encoding ? 4 : size, packets: encoding ? size / 4 : 1, description: description)
        description.initialize(to: AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: size))
        var packets = encoding ? 1 : UInt32(output.count / 4)
        let status = output.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            return AudioConverterFillComplexBuffer(converter, { _, number, list, description, user in
                guard let feed = user?.assumingMemoryBound(to: Feed.self), feed.pointee.packets > 0, number.pointee > 0 else {
                    number.pointee = 0
                    return MicOpus.done
                }
                number.pointee = min(number.pointee, feed.pointee.packets)
                let bytes = number.pointee * feed.pointee.packetSize
                list.pointee.mNumberBuffers = 1
                list.pointee.mBuffers = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: feed.pointee.bytes + feed.pointee.offset)
                feed.pointee.packets -= number.pointee
                feed.pointee.offset += Int(bytes)
                description?.pointee = feed.pointee.description
                return noErr
            }, &feed, &packets, &list, encoding ? self.description : nil)
        }
        guard status == noErr || status == Self.done, packets > 0 else { return nil }
        return encoding ? Int(description.pointee.mDataByteSize) : Int(packets)
    }

    func encode(_ samples: UnsafeBufferPointer<Float>) -> Data? {
        guard encoding, samples.count == MicPacket.samples, let size = convert(UnsafeRawBufferPointer(samples)),
              (1...MicPacket.maxPayload).contains(size) else { return nil }
        return Data(output[..<size])
    }

    /// 开头几帧可能少于 960 个采样，是解码器自己裁掉的。返回 nil 后要换一个新的解码器。
    func decode(_ packet: Data) -> [Float]? {
        guard !encoding, (1...MicPacket.maxPayload).contains(packet.count),
              let count = packet.withUnsafeBytes({ convert($0) }), count <= MicPacket.samples else { return nil }
        return output.withUnsafeBytes { raw in
            raw.bindMemory(to: Float.self)[..<count].map { $0.isFinite ? min(1, max(-1, $0)) : 0 }
        }
    }
}

/// 抖动缓冲：先攒 60 ms 再放，断粮或老有迟到的就加深，最多 140 ms；存货一直用不到就慢慢减回来。
/// 积压超过目标 90 ms 就丢旧的追上。
struct MicJitter {
    enum Output: Equatable { case packet(Data), lost, wait }
    struct Stats: Equatable { var lost = 0, late = 0, skipped = 0 }
    static let start = 3, deepest = 7
    static let window = 500, spare = 2_400 // 10 秒里存货始终多于 50 ms，才减 20 ms
    /// 开始放之前要攒的帧数。
    private(set) var target: Int
    private(set) var stats = Stats()
    /// 存货太多，调用方遇到停顿时可以少放一帧，放掉后设回 false。
    var excess = false
    var ended = false
    private var packets: [UInt16: Data] = [:]
    private var next: UInt16?
    private var buffering = true, played = false
    private var lateInWindow = 0, popped = 0, lowest = Int.max, hold = false
    var isEmpty: Bool { packets.isEmpty }
    var count: Int { packets.count }
    private var limit: Int { 7_200 + (target - Self.start) * MicPacket.samples }

    init(target: Int = MicJitter.start) { self.target = target }

    /// 同一条网络上的下一段：接着用学到的深度，平稳的时间也接着算。
    func following() -> MicJitter {
        var new = MicJitter(target: target)
        (new.lateInWindow, new.popped, new.lowest) = (lateInWindow, popped, lowest)
        return new
    }

    mutating func push(_ frame: MicPacket.Frame) {
        let seq = frame.sequence
        if let expected = next {
            let ahead = MicPacket.distance(seq, expected)
            if abs(ahead) > 50 || (frame.first && ahead < 0 && played) {
                let old = stats
                self = following() // 换了一段新的
                stats = old
                next = seq
            } else if ahead < 0 {
                guard !played else { // 晚到的旧帧
                    guard !ended else { return } // 说完以后才到的，不说明网络
                    stats.late += 1
                    // 加深也等不到的不算；偶尔一次也不值得加深。
                    if ahead >= -Self.deepest { lateInWindow += 1 }
                    if lateInWindow == 2 { deepen(); hold = true }
                    return
                }
                next = seq
            }
        } else {
            next = seq
        }
        packets[seq] = frame.payload
    }

    /// 断粮后又接上了，说明包来得比存货晚。
    mutating func deepen() {
        target = min(Self.deepest, target + 1)
        excess = false
        restartWindow()
    }

    private mutating func restartWindow() { (lateInWindow, popped, lowest) = (0, 0, .max) }

    /// queued：已经解码、还没放出去的采样数。
    mutating func pop(queued: Int) -> Output {
        guard var expected = next else { return .wait }
        if queued + packets.count * MicPacket.samples > limit {
            while queued + packets.count * MicPacket.samples > target * MicPacket.samples, let old = earliest(expected) {
                packets[old] = nil
                stats.skipped += 1
                expected = old &+ 1
            }
            expected = earliest(expected) ?? expected
            next = expected
        }
        guard let seq = earliest(expected) else {
            if queued == 0 { buffering = true }
            return .wait
        }
        if buffering {
            guard ended || packets.count >= target else { return .wait }
        } else if (1...4).contains(MicPacket.distance(seq, expected)), !ended {
            // 缺了一帧：手上还有就等等乱序的，快没了就补静音。
            if queued > 480 { return .wait }
            stats.lost += 1
            // 刚加深过：这次补了静音也接着等它，存货就多出一帧。
            if hold { hold = false } else { next = expected &+ 1 }
            return .lost
        }
        buffering = false
        played = true
        next = seq &+ 1
        defer { review(queued + packets.count * MicPacket.samples) }
        return .packet(packets.removeValue(forKey: seq)!)
    }

    private mutating func review(_ stock: Int) {
        guard !ended else { return } // 收尾时存货本来就会放空
        (popped, lowest) = (popped + 1, min(lowest, stock))
        guard popped >= Self.window else { return }
        if lowest > Self.spare {
            target = max(Self.start, target - 1)
            excess = true
        }
        restartWindow()
    }

    private func earliest(_ expected: UInt16) -> UInt16? {
        packets.keys.min { MicPacket.distance($0, expected) < MicPacket.distance($1, expected) }
    }
}

/// 一段声音的音量。只留统计，不留声音。
struct MicLevel {
    private var sum = 0.0, count = 0, peak: Float = 0
    private(set) var frames = 0, zeros = 0

    /// 返回这一帧是不是停顿：比这一段的平均音量低 12 dB 以上。
    @discardableResult mutating func add(_ samples: [Float]) -> Bool {
        let square = samples.reduce(0.0) { $0 + Double($1 * $1) }, top = samples.reduce(0) { max($0, abs($1)) }
        (sum, count, peak, frames) = (sum + square, count + samples.count, max(peak, top), frames + 1)
        if top == 0 { zeros += 1 }
        return square * Double(count) * 16 <= sum * Double(samples.count)
    }

    var text: String {
        func db(_ x: Double) -> String { x > 0 ? String(format: "%.0f dB", 20 * log10(x)) : "无声" }
        return "音量平均 \(db(count > 0 ? (sum / Double(count)).squareRoot() : 0))，峰值 \(db(Double(peak)))，全零 \(zeros) 帧"
    }
}

enum MicLog {
    private static let logger = Logger(subsystem: "com.reddawn.tailremote", category: "Mic")
    /// 只写统计和状态，不写声音内容。
    static func write(_ text: String) { logger.notice("\(text, privacy: .public)") }
}
