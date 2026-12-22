import Foundation

/// Opus/48000/2, one 20 ms packet per sequence number. No buffering or clock
/// arithmetic runs on the real-time render thread.
struct AudioJitter {
    struct Packet: Equatable {
        let sequence: UInt16
        let timestamp: UInt32
        let payload: Data
    }

    enum Output: Equatable {
        case packet(Packet, discontinuity: Bool, skippedSamples: Int64)
        case silence
        case buffering
    }

    static let samples = 960
    static let capacity = 8
    private var packets: [UInt16: Packet] = [:]
    private var expected: UInt16?
    private var lastTimestamp: UInt32?
    private var concealed = 0
    private var candidates: [Packet] = []
    private var starting = true
    private var restarted = false
    var count: Int { packets.count }

    private func diff(_ a: UInt16, _ b: UInt16) -> Int { Int(Int16(bitPattern: a &- b)) }

    mutating func push(_ packet: Packet) {
        let seq = packet.sequence
        guard packets[seq] == nil else { return }
        let next = expected ?? seq
        let delta = diff(seq, next)
        if delta > Self.capacity * 4 || delta < -1024 {
            // A single far-away packet must not discard a healthy stream.
            if let last = candidates.last, seq != last.sequence &+ 1 { candidates.removeAll() }
            candidates.append(packet)
            guard candidates.count == 3 else { return }
            packets.removeAll(keepingCapacity: true)
            for p in candidates { packets[p.sequence] = p }
            expected = candidates[0].sequence
            candidates.removeAll()
            if delta < 0 || delta > 1024 {
                lastTimestamp = nil
                concealed = 0
                restarted = true
            }
            return
        }
        if delta < 0 {
            guard starting, -delta < Self.capacity else { return }
            expected = seq
        } else if expected == nil {
            expected = seq
        }
        candidates.removeAll(keepingCapacity: true)
        packets[seq] = packet
        if delta >= Self.capacity || packets.count > Self.capacity {
            // Keep the newest window. A burst must not turn into an equally
            // long backlog of silence. Account for the gap when actually played.
            let newest = packets.keys.max { diff($0, next) < diff($1, next) } ?? seq
            packets = packets.filter { diff(newest, $0.key) < Self.capacity }
            expected = packets.keys.max { diff(newest, $0) < diff(newest, $1) }
        }
    }

    mutating func pop(queuedPCM: Bool = false) -> Output {
        guard var seq = expected, !packets.isEmpty, !starting || packets.count >= 2 else { return .buffering }
        starting = false
        if packets[seq] == nil {
            // A single successor may just have overtaken the expected packet.
            // While PCM is still scheduled, allow one arrival or completion
            // to resolve that ambiguity without advancing the playout cursor.
            if queuedPCM, concealed == 0, packets.count == 1, packets[seq &+ 1] != nil {
                return .buffering
            }
            guard let earliest = packets.keys.min(by: { diff($0, seq) < diff($1, seq) }) else { return .buffering }
            if concealed < 4 {
                expected = seq &+ 1
                concealed += 1
                return .silence
            }
            seq = earliest
        }
        guard let packet = packets.removeValue(forKey: seq) else { return .buffering }
        expected = seq &+ 1
        let covered = Int64((1 + concealed) * Self.samples)
        let elapsed = lastTimestamp.map { Int64(Int32(bitPattern: packet.timestamp &- $0)) } ?? covered
        let changed = restarted || elapsed != covered
        restarted = false
        lastTimestamp = packet.timestamp
        concealed = 0
        return .packet(packet, discontinuity: changed, skippedSamples: max(0, elapsed - covered))
    }
}
