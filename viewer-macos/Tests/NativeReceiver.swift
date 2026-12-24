import AVFoundation
import CCNativeRTC
import Foundation
@testable import TailRemote

/// Synthetic input, private loopback and offline manual rendering only.
@main struct NativeReceiverTests {
    static func videoAdmission() {
        func limit(_ pending: Int, pixels: Int = 3600 * 2338, hevc: Bool = false, key: Bool = false,
                   settling: Bool = false, elapsed: Int64 = 33_333_333, largeAVC: Bool = false) -> Bool {
            TailRTCSession.limitPendingVideo(pixels: pixels, hevc: hevc, key: key, settling: settling,
                                             lastNs: 1, currentNs: 1 + elapsed, largeAVC: largeAVC, pending: pending)
        }
        precondition(!limit(1) && limit(2) && limit(3))
        precondition(!limit(2, pixels: 3840 * 2160) && !limit(2, hevc: true))
        precondition(!limit(2, key: true) && !limit(2, settling: true) && !limit(2, elapsed: 100_000_000))
        precondition(limit(2, pixels: 3456 * 2234, largeAVC: true))
        precondition(!limit(1, pixels: 3456 * 2234, largeAVC: true) && !limit(2, pixels: 3456 * 2234))
        precondition(!limit(2, pixels: 2560 * 1440, largeAVC: true))
        precondition(!limit(2, pixels: 3456 * 2234, key: true, largeAVC: true))
        precondition(!limit(2, pixels: 3456 * 2234, settling: true, largeAVC: true))
        precondition(!limit(2, pixels: 3456 * 2234, hevc: true, largeAVC: true))

        let packetBudget = TailRTCSession.videoPacketBudget50ms(bitrate:)
        precondition(packetBudget(300_000) == 8 && packetBudget(4_000_000) == 20)
        precondition(packetBudget(25_000_000) == 130 && packetBudget(50_000_000) == 256)

        // Do not discard a requested refresh under pressure. A subsequent
        // small keyframe ends this mode, ordinary inter frames do not.
        var rate = TailRTCSession.FirstPictureRate()
        func tick(_ age: UInt64, large: Bool = true, nacks: UInt64 = 1, plis: UInt64 = 2,
                  target: Int = 2_500_000, ceiling: Int = 25_000_000) -> Int? {
            rate.tick(nowNs: 1 + age, firstNs: 1, largeKey: large ? .h264 : nil, nacks: nacks, plis: plis,
                      target: target, ceiling: ceiling)
        }
        precondition(tick(1_499_999_999) == nil)
        precondition(tick(1_500_000_000, large: false) == nil)
        precondition(tick(1_500_000_000, nacks: 0) == nil && tick(1_500_000_000, plis: 1) == nil)
        precondition(tick(1_500_000_000, target: 2_000_000) == nil)
        precondition(tick(1_500_000_000, target: 3_000_001) == nil)
        precondition(tick(1_500_000_000, ceiling: 3_000_000) == nil)
        precondition(tick(1_500_000_000) == 2_000_000)
        precondition(tick(5_499_999_999) == nil)
        precondition(tick(5_500_000_000) == 25_000_000 && !rate.finish())
        rate = TailRTCSession.FirstPictureRate()
        precondition(tick(2_000_000_000) == 2_000_000)
        precondition(rate.finish() && !rate.finish() && tick(2_100_000_000) == nil)
        rate = TailRTCSession.FirstPictureRate()
        precondition(!rate.finish() && tick(2_000_000_000) == nil)
        rate = TailRTCSession.FirstPictureRate()
        precondition(tick(5_000_000_000) == nil && rate.finished)

        var hevcStartupRate = TailRTCSession.FirstPictureRate()
        func tickHEVC(_ age: UInt64, target: Int = 4_000_000, ceiling: Int = 40_000_000,
                      nacks: UInt64 = 1, plis: UInt64 = 2) -> Int? {
            hevcStartupRate.tick(nowNs: age + 1, firstNs: 1, largeKey: .hevc, nacks: nacks, plis: plis,
                          target: target, ceiling: ceiling)
        }
        precondition(tickHEVC(599_999_999) == nil)
        precondition(tickHEVC(600_000_000, nacks: 0) == nil)
        precondition(tickHEVC(600_000_000, plis: 1) == nil)
        precondition(tickHEVC(600_000_000, target: 4_000_001) == nil)
        precondition(tickHEVC(600_000_000, target: 2_000_000) == nil)
        precondition(tickHEVC(600_000_000, target: 2_500_000, ceiling: 3_000_000) == nil)
        precondition(tickHEVC(600_000_000) == 2_000_000)
        precondition(tickHEVC(4_599_999_999) == nil)
        precondition(tickHEVC(4_600_000_000) == 40_000_000 && !hevcStartupRate.finish())
        hevcStartupRate = TailRTCSession.FirstPictureRate()
        precondition(tickHEVC(1_000_000_000) == 2_000_000)
        precondition(hevcStartupRate.finish() && !hevcStartupRate.finish() && tickHEVC(2_000_000_000) == nil)

        var hevc = TailRTCSession.SessionState()
        hevc.recordVideoFrame(key: true, packets: 300, nowNs: 1, hevc: true)
        precondition(hevc.largeKeyframe == nil)
        hevc.directPath = true
        hevc.targetBitrateBps = 4_000_000
        hevc.recordVideoFrame(key: true, packets: 95, nowNs: 2, hevc: true)
        precondition(!hevc.deferVideoFrame(pending: 800, forceKeyFrame: false))
        precondition(!hevc.deferVideoFrame(pending: 0, forceKeyFrame: false, encodingKey: true))
        precondition(hevc.deferVideoFrame(pending: 0, forceKeyFrame: true, encodingKey: true))
        precondition(hevc.pendingKeyFrame && hevc.waitingForVideoQueue)
        hevc.pendingKeyFrame = false
        hevc.recordVideoFrame(key: true, packets: 96, nowNs: 3, hevc: true)
        precondition(hevc.largeKeyframe == .hevc && !hevc.largeAVCKeyframe)
        precondition(hevc.deferVideoFrame(pending: 0, forceKeyFrame: false, encodingKey: true))
        precondition(!hevc.deferVideoFrame(pending: 19, forceKeyFrame: false))
        precondition(hevc.deferVideoFrame(pending: 20, forceKeyFrame: false) && !hevc.pendingKeyFrame)
        hevc.targetBitrateBps = 25_000_000
        hevc.pendingBitrateBps = 25_000_000
        precondition(hevc.consumeVideoBitrate(refresh: true) == 25_000_000)
        precondition(!hevc.deferVideoFrame(pending: 129, forceKeyFrame: false))
        precondition(hevc.deferVideoFrame(pending: 130, forceKeyFrame: false))
        precondition(!hevc.deferVideoFrame(pending: 63, forceKeyFrame: true))
        precondition(hevc.deferVideoFrame(pending: 64, forceKeyFrame: true) && hevc.pendingKeyFrame)
        hevc.recordVideoFrame(key: false, packets: 8, nowNs: 4, hevc: true)
        precondition(hevc.deferVideoFrame(pending: 64, forceKeyFrame: false))
        hevc.recordVideoFrame(key: true, packets: 0, nowNs: 5, hevc: true)
        precondition(hevc.largeKeyframe == .hevc)
        hevc.recordVideoFrame(key: true, packets: 42, nowNs: 6, hevc: true)
        precondition(hevc.largeKeyframe == nil && !hevc.deferVideoFrame(pending: 512, forceKeyFrame: true))
        precondition(hevc.recordVideoFrame(key: true, packets: -1, nowNs: 7, hevc: true))
        precondition(!hevc.recordVideoFrame(key: true, packets: -1, nowNs: 8, hevc: true))
        precondition(hevc.largeKeyframe == .hevc && hevc.retriedRefresh)
        hevc.fixedBenchmarkBitrateBps = 2_000_000
        precondition(!hevc.deferVideoFrame(pending: 512, forceKeyFrame: true, encodingKey: true))

        var dropped = TailRTCSession.SessionState()
        dropped.targetBitrateBps = 4_000_000
        func quick(_ lowLatency: Bool = true, pixels: Int = 3200 * 2000, settling: Bool = false,
                   hasPicture: Bool = true) -> Bool {
            dropped.useFasterRefreshRetry(lowLatency: lowLatency, pixels: pixels, settling: settling,
                                          viewerHasPicture: hasPicture)
        }
        dropped.keyFrameDropCount = 1
        precondition(!quick())
        dropped.directPath = true
        precondition(!quick())
        dropped.recordVideoFrame(key: true, packets: 256, nowNs: 1)
        precondition(quick() && !quick(false) && !quick(pixels: 2560 * 1440) && !quick(settling: true))
        precondition(!quick(hasPicture: false))
        dropped.targetBitrateBps = 3_999_999
        precondition(!quick())
        dropped.targetBitrateBps = 5_000_000
        dropped.fixedBenchmarkBitrateBps = 5_000_000
        precondition(!quick())
        dropped.fixedBenchmarkBitrateBps = nil
        for n in 0...5 {
            dropped.keyFrameDropCount = n
            precondition(quick() == (1...3).contains(n))
        }
        dropped.keyFrameDropCount = 2
        dropped.recordVideoFrame(key: true, packets: 255, nowNs: 2)
        precondition(!quick())
        dropped.recordVideoFrame(key: true, packets: 500, nowNs: 3, hevc: true)
        precondition(!quick())
        dropped.recordVideoFrame(key: true, packets: 500, nowNs: 4)
        dropped.directPath = false
        precondition(!quick())

        var motionQueue = TailRTCSession.SessionState()
        let lagNs: Int64 = 17_000_000
        func merge(_ age: Int64, area: Int = 3200 * 2000, origin: Int64 = 1_000_000_000,
                   visible: Bool = true) -> Bool {
            motionQueue.shouldMergeMotion(pixels: area, capturedNs: origin, nowNs: origin + age,
                                          viewerHasPicture: visible)
        }
        let uhd = 3840 * 2160
        precondition(!merge(lagNs, area: uhd))
        motionQueue.queuedKeyFrame = true
        precondition(merge(0, area: uhd, visible: false) && !merge(lagNs))
        motionQueue.directPath = true
        precondition(!merge(lagNs))
        motionQueue.recordVideoFrame(key: true, packets: 256, nowNs: 1)
        precondition(!merge(lagNs - 1) && merge(lagNs) && merge(5_000_000_000))
        precondition(!merge(lagNs, visible: false))
        precondition(!merge(lagNs, area: 2560 * 1440) && merge(lagNs, area: 2560 * 1440 + 1))
        precondition(!merge(-1) && !merge(lagNs, origin: 0) && !merge(lagNs, origin: -1))
        motionQueue.pendingKeyFrame = true
        precondition(!merge(lagNs) && !merge(lagNs, area: uhd))
        motionQueue.pendingKeyFrame = false
        motionQueue.keyFrameDropCount = 1
        precondition(!merge(lagNs))
        motionQueue.keyFrameDropCount = 0
        motionQueue.fixedBenchmarkBitrateBps = 4_000_000
        precondition(!merge(lagNs) && merge(0, area: uhd))
        motionQueue.fixedBenchmarkBitrateBps = nil
        motionQueue.directPath = false
        precondition(!merge(lagNs))
        motionQueue.directPath = true
        motionQueue.recordVideoFrame(key: true, packets: 500, nowNs: 2, hevc: true)
        precondition(!merge(lagNs))

        var inflight = TailRTCSession.SessionState()
        inflight.directPath = true
        inflight.refreshStartUs = 100
        precondition(inflight.refreshInFlight(nowUs: 100))
        precondition(inflight.refreshInFlight(nowUs: 250_099))
        precondition(!inflight.refreshInFlight(nowUs: 250_100))
        precondition(!inflight.deferVideoFrame(pending: 0, forceKeyFrame: false, encodingKey: true))
        precondition(inflight.deferVideoFrame(pending: 0, forceKeyFrame: true, encodingKey: true))
        precondition(inflight.deferVideoFrame(pending: 0, forceKeyFrame: false, encodingKey: true))
        inflight.completeRefresh(startUs: 99)
        precondition(inflight.refreshStartUs == 100)
        inflight.completeRefresh(startUs: 100)
        precondition(!inflight.refreshInFlight(nowUs: 150) && inflight.pendingKeyFrame)
        precondition(!inflight.deferVideoFrame(pending: 0, forceKeyFrame: false))

        var refresh = TailRTCSession.SessionState()
        refresh.directPath = true
        refresh.targetBitrateBps = 18_000_000
        refresh.recordVideoFrame(key: true, packets: 255, nowNs: 200)
        precondition(refresh.consumeVideoBitrate(refresh: true) == nil)
        refresh.recordVideoFrame(key: true, packets: 256, nowNs: 300)
        precondition(refresh.consumeVideoBitrate(refresh: true) == 10_000_000)
        precondition(refresh.consumeVideoBitrate(refresh: false) == 18_000_000)
        precondition(refresh.consumeVideoBitrate(refresh: false) == nil)
        refresh.pendingBitrateBps = 6_000_000
        precondition(refresh.consumeVideoBitrate(refresh: true) == 6_000_000)
        precondition(refresh.recordVideoFrame(key: true, packets: -1, nowNs: 2_000_000_400))
        precondition(!refresh.recordVideoFrame(key: true, packets: -1, nowNs: 2_000_000_500))
        precondition(refresh.consumeVideoBitrate(refresh: true) == 8_000_000)
        refresh.pendingBitrateBps = 7_000_000
        precondition(refresh.consumeVideoBitrate(refresh: false) == 7_000_000)
        refresh.recordVideoFrame(key: true, packets: 50, nowNs: 2_000_000_600)
        precondition(!refresh.retriedRefresh && !refresh.largeAVCKeyframe)
        refresh.lastKeyframeRequestCallbackNs = 2_000_000_800
        precondition(!refresh.recordVideoFrame(key: true, packets: -1, nowNs: 2_000_000_700))

        var avc = TailRTCSession.SessionState()
        avc.recordVideoFrame(key: true, packets: 500, nowNs: 100)
        precondition(!avc.largeAVCKeyframe)
        precondition(!avc.deferVideoFrame(pending: 500, forceKeyFrame: true, encodingKey: true))
        avc.directPath = true
        precondition(!avc.deferVideoFrame(pending: 1024, forceKeyFrame: true) && !avc.pendingKeyFrame)
        avc.recordVideoFrame(key: true, packets: 255, nowNs: 100)
        precondition(!avc.deferVideoFrame(pending: 512, forceKeyFrame: true))
        avc.recordVideoFrame(key: true, packets: 256, nowNs: 100)
        precondition(!avc.deferVideoFrame(pending: 319, forceKeyFrame: false))
        precondition(avc.deferVideoFrame(pending: 320, forceKeyFrame: false) && !avc.pendingKeyFrame)
        precondition(avc.waitingForVideoQueue)
        precondition(!avc.deferVideoFrame(pending: 63, forceKeyFrame: true))
        precondition(avc.deferVideoFrame(pending: 64, forceKeyFrame: true) && avc.pendingKeyFrame)
        avc.recordVideoFrame(key: false, packets: 1, nowNs: 100)
        precondition(avc.deferVideoFrame(pending: 64, forceKeyFrame: false))
        precondition(!avc.deferVideoFrame(pending: 63, forceKeyFrame: false) && avc.pendingKeyFrame)
        avc.recordVideoFrame(key: true, packets: 80, nowNs: 100)
        precondition(!avc.deferVideoFrame(pending: 900, forceKeyFrame: false))
        avc.recordVideoFrame(key: false, packets: -1, nowNs: 100)
        avc.recordVideoFrame(key: true, packets: 0, nowNs: 100)
        precondition(avc.deferVideoFrame(pending: 64, forceKeyFrame: false))
        avc.targetBitrateBps = 1_920_000
        precondition(!avc.deferVideoFrame(pending: 9, forceKeyFrame: false))
        precondition(avc.deferVideoFrame(pending: 10, forceKeyFrame: false))
        avc.targetBitrateBps = 300_000
        precondition(!avc.deferVideoFrame(pending: 7, forceKeyFrame: false))
        precondition(avc.deferVideoFrame(pending: 8, forceKeyFrame: true))
        avc.fixedBenchmarkBitrateBps = 4_000_000
        precondition(!avc.deferVideoFrame(pending: 900, forceKeyFrame: true))

        // A 130 ms first decode at up to 120 fps must not lose reference
        // pictures. Bound the startup exception by time, bytes and count.
        var burst = NativeSink.Gate()
        for i in 0..<48 {
            precondition(burst.admitVideo(key: i == 0, size: 1024, now: UInt64(i) * 8_000_000))
        }
        precondition(!burst.admitVideo(key: false, size: 1, now: 399_999_999))
        for _ in 0..<48 { burst.completeVideo(size: 1024) }
        precondition(burst.videoCount == 0 && burst.videoBytes == 0)
        var large = NativeSink.Gate()
        for i in 0..<4 {
            precondition(large.admitVideo(key: i == 0, size: NativeSink.Gate.unitLimit / 4, now: 0))
        }
        precondition(!large.admitVideo(key: false, size: 1, now: 1))
        precondition(large.videoBytes == NativeSink.Gate.unitLimit)
        var expired = NativeSink.Gate()
        for i in 0..<4 { precondition(expired.admitVideo(key: i == 0, size: 1, now: 0)) }
        precondition(!expired.admitVideo(key: false, size: 1, now: 400_000_000))

        var recovery = NativeSink.Gate()
        precondition(recovery.admitVideo(key: true, size: 1024, now: 0))
        recovery.completeVideo(size: 1024)
        for n in 0..<6 {
            precondition(recovery.admitVideo(key: false, size: 1024, now: 80_000_000 + UInt64(n) * 100_000))
        }
        // A recovered group was previously followed by a rejected live
        // reference 10–19 ms later, even when the decoder was catching up.
        recovery.completeVideo(size: 1024)
        precondition(recovery.admitVideo(key: false, size: 1024, now: 98_756_000))
        precondition(recovery.admitVideo(key: false, size: 1024, now: 116_000_000))
        precondition(!recovery.admitVideo(key: false, size: 1024, now: 120_000_000))
        for _ in 0..<7 { recovery.completeVideo(size: 1024) }
        precondition(recovery.videoBytes == 0 && recovery.videoCount == 0)

        var stalled = NativeSink.Gate()
        precondition(stalled.admitVideo(key: true, size: 1024, now: 0))
        stalled.completeVideo(size: 1024)
        for i in 0..<4 {
            precondition(stalled.admitVideo(key: false, size: 1024, now: UInt64(i + 1) * 5_000_000))
        }
        // A long gap alone must not expand a queue that is already full.
        precondition(!stalled.admitVideo(key: false, size: 1024, now: 100_000_000))

        var gate = NativeSink.Gate()
        precondition(gate.admitVideo(key: true, size: 4096, now: 0))
        gate.completeVideo(size: 4096)
        for i in 0..<4 { precondition(gate.admitVideo(key: i == 0, size: 8, now: 1)) }
        precondition(!gate.admitVideo(key: false, size: 8, now: 2))
        gate.completeVideo(size: 8)
        precondition(!gate.admitVideo(key: false, size: 8, now: 3))
        precondition(gate.lostReference && gate.dropped == 2)
        precondition(gate.reservePLI(now: 0) && !gate.reservePLI(now: 300_000_000))
        gate.pendingPLI = false
        precondition(!gate.reservePLI(now: 199_999_999) && gate.reservePLI(now: 200_000_000))
        precondition(gate.admitVideo(key: true, size: 8, now: 4) && !gate.lostReference)
        gate.completeVideo(size: 8)
        precondition(!gate.admitVideo(key: true, size: 0, now: 5) && gate.lostReference)
        precondition(!gate.admitVideo(key: true, size: NativeSink.Gate.unitLimit + 1, now: 6))
        gate.stopped = true
        gate.pendingPLI = false
        precondition(!gate.reservePLI(now: 1_000_000_000) && !gate.admitVideo(key: true, size: 1, now: 7))

        let first = LinkStats(path: "本机回环", rttMs: 0.6, videoBytes: 1, packets: 100, lost: 1, at: 1, previous: nil)
        let next = LinkStats(path: "本机回环", rttMs: .nan, videoBytes: 1_000_001, packets: 199, lost: 2, at: 3, previous: first)
        precondition(first.rttMs == 1 && first.mbps == nil && next.rttMs == nil && next.jitterMs == nil)
        precondition(next.mbps == 4 && next.lossPercent == 1)
        print("视频入口上限、丢帧重同步、关键帧请求限频、视频统计通过")
    }

    static func jitter() {
        func packet(_ n: Int, extra: Int = 0) -> AudioJitter.Packet {
            .init(sequence: 65534 &+ UInt16(truncatingIfNeeded: n),
                  timestamp: (UInt32.max - 959) &+ UInt32(truncatingIfNeeded: n * 960 + extra),
                  payload: Data([UInt8(truncatingIfNeeded: n)]))
        }
        var q = AudioJitter()
        q.push(packet(1))
        precondition(q.pop() == .buffering)
        for n in [0, 3, 2, 2] { q.push(packet(n)) }
        for n in 0..<4 { precondition(q.pop() == .packet(packet(n), discontinuity: false, skippedSamples: 0)) }
        q.push(packet(2))
        q.push(packet(20_000))
        q.push(packet(4))
        precondition(q.pop() == .packet(packet(4), discontinuity: false, skippedSamples: 0))
        precondition(q.pop() == .buffering)
        for n in 0..<3 { q.push(packet(500 + n)) }
        precondition(q.pop() == .packet(packet(500), discontinuity: true, skippedSamples: 495 * 960))
        for n in 0..<3 { q.push(packet(-10_000 + n)) }
        precondition(q.pop() == .packet(packet(-10_000), discontinuity: true, skippedSamples: 0))

        // The player still has PCM for one packet. Reordering across the
        // sequence wrap must not commit a silent buffer ahead of its deadline.
        var swapped = AudioJitter()
        swapped.push(packet(0))
        swapped.push(packet(2))
        precondition(swapped.pop() == .packet(packet(0), discontinuity: false, skippedSamples: 0))
        precondition(swapped.pop(queuedPCM: true) == .buffering && swapped.count == 1)
        var missing = swapped
        var confirmed = swapped
        swapped.push(packet(1))
        precondition(swapped.pop(queuedPCM: true) == .packet(packet(1), discontinuity: false, skippedSamples: 0))
        precondition(swapped.pop() == .packet(packet(2), discontinuity: false, skippedSamples: 0))
        // A playback completion or a second future packet ends the wait.
        precondition(missing.pop(queuedPCM: false) == .silence)
        missing.push(packet(1))
        precondition(missing.pop() == .packet(packet(2), discontinuity: false, skippedSamples: 0))
        confirmed.push(packet(3))
        precondition(confirmed.pop(queuedPCM: true) == .silence)
        precondition(confirmed.pop() == .packet(packet(2), discontinuity: false, skippedSamples: 0))

        for loss in 0...9 {
            for burst in [1, 2, 8, 9, 11, 18, 22, 24] {
                var buffer = AudioJitter()
                let pause = ((loss + burst) % 3) * 4_800
                buffer.push(packet(0))
                buffer.push(packet(1))
                _ = buffer.pop()
                _ = buffer.pop()
                for n in 0..<burst {
                    buffer.push(packet(2 + loss + n, extra: pause))
                    precondition(buffer.count <= 8)
                }
                var silence = 0
                while true {
                    let output = buffer.pop()
                    if output == .silence { silence += 1; precondition(silence <= 4); continue }
                    let missing = loss + max(burst - 8, 0)
                    let gap = Int64((missing - silence) * 960 + pause)
                    precondition(output == .packet(packet(2 + missing, extra: pause), discontinuity: gap != 0, skippedSamples: gap))
                    break
                }
            }
        }
        print("音频乱序、重复、迟到、流重启、双回绕及 80 组断档和突发通过")
    }

    static func stereo(_ index: Int) -> [Int16] {
        var pcm = [Int16](repeating: 0, count: 1920)
        for n in 0..<960 {
            let phase = 2 * Double.pi * Double(index * 960 + n) / 48_000
            pcm[n * 2] = Int16(sin(phase * 1000) * 16383)
            pcm[n * 2 + 1] = Int16(sin(phase * 1500) * 16383)
        }
        return pcm
    }

    static func audio() {
        guard let encoder = AudioToolboxOpusEncoder(), let decoder = NativeOpusDecoder() else {
            preconditionFailure("音频编解码器初始化失败")
        }
        var packets = 0, samples = 0, first = 0
        for i in 0..<500 {
            stereo(i).withUnsafeBufferPointer { data in
                encoder.pushPCM(data) { bytes, count in
                    precondition((1...480).contains(count))
                    guard let buffer = decoder.decode(Data(bytes: bytes, count: count), format: NativeAudio.format) else {
                        preconditionFailure("音频解码失败")
                    }
                    let frames = Int(buffer.frameLength)
                    if packets == 0 { first = frames } else { precondition(frames == 960) }
                    if i == 250 {
                        func power(_ channel: Int, _ hz: Double) -> Double {
                            let signal = buffer.floatChannelData![channel]
                            var x = 0.0, y = 0.0
                            for j in 0..<frames {
                                let angle = Double(j) * 2 * .pi * hz / 48_000
                                x += Double(signal[j]) * cos(angle)
                                y += Double(signal[j]) * sin(angle)
                            }
                            return x * x + y * y
                        }
                        precondition(power(0, 1000) > 100 * power(0, 1500))
                        precondition(power(1, 1500) > 100 * power(1, 1000))
                    }
                    samples += frames
                    packets += 1
                }
            }
            precondition(packets == i + 1)
        }
        precondition((1...960).contains(first) && samples == 499 * 960 + first)
        precondition(decoder.decode(Data(), format: NativeAudio.format) == nil)
        precondition(decoder.decode(Data(count: 1276), format: NativeAudio.format) == nil)
        let silence = NativeAudio.silence()!
        for ch in 0..<2 {
            precondition((0..<960).allSatisfy { silence.floatChannelData![ch][$0] == 0 })
        }
        print("Opus 500/500 包，立体声与静音通过，首包实测 \(first) 帧，总 PCM \(samples) 帧")
    }

    /// 播放途中输出设备变化：引擎被系统停掉、一时起不来、刚检查完就停，都不能退出，恢复后要继续出声。
    static func audioRecovery() {
        guard let encoder = AudioToolboxOpusEncoder() else { preconditionFailure("音频编码器初始化失败") }
        let audio = NativeAudio { preconditionFailure("声音出错不能断开连接") }
        // 优化编译时断言不带说明，先写出是哪一步。
        func check(_ ok: Bool, _ step: String) {
            if !ok { print("声音恢复没通过：\(step)") }
            precondition(ok)
        }
        var n = 0
        /// 送 10 包，返回新放出的块数。
        func feed() -> Int {
            let before = audio.observed.buffers
            for _ in 0..<10 {
                stereo(n).withUnsafeBufferPointer { data in
                    encoder.pushPCM(data) { audio.push($0, count: $1, sequence: UInt16(n), timestamp: UInt32(n * 960)) }
                }
                n += 1
                audio.onQueue { _ in }
            }
            return audio.observed.buffers - before
        }
        check(feed() >= 8 && audio.observed.audible, "正常出声")
        audio.onQueue { $0!.stop() }
        check(feed() >= 8, "引擎停掉后没有重建")

        var old: ObjectIdentifier?
        audio.onQueue { engine in
            old = ObjectIdentifier(engine!)
            engine!.stop()
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine!)
        }
        audio.onQueue { _ in }
        audio.onQueue { check($0 == nil || ObjectIdentifier($0!) != old, "收到设备变化通知后没有丢掉旧引擎") }
        check(feed() >= 8, "收到设备变化通知后没有继续出声")

        audio.onQueue { audio.beforePlay = { $0.stop() }; $0!.stop() }
        check(feed() == 0, "播放前引擎停了，却当作放出了声音")
        audio.onQueue { _ in audio.beforePlay = nil; audio.failStart = true }
        Thread.sleep(forTimeInterval: 1.1)
        check(feed() == 0, "输出设备起不来，却当作放出了声音")
        audio.onQueue { _ in audio.failStart = false }
        Thread.sleep(forTimeInterval: 1.1)
        check(feed() >= 8, "输出设备恢复后没有继续出声")
        audio.stop()
        audio.finish()
        print("播放途中引擎停掉、起不来、播放前停掉都不退出，恢复后继续出声")
    }

    @MainActor static func wait(_ state: () -> String = { "" }, _ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let until = clock.now + .seconds(5)
        while !condition() {
            if clock.now >= until { print("本机回环超时", state()); fflush(stdout) } // 崩溃前先写出来
            precondition(clock.now < until, "本机回环超时")
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    @MainActor static func simultaneous() async throws {
        let backend = TailRTCBackend(useSystemAudioCapture: false)
        for round in 0..<4 {
            let senders = try [backend.makeSession(), backend.makeSession()]
            let viewers = [Receiver(), Receiver()]
            defer { for viewer in viewers { viewer.close() }; for sender in senders { sender.close() } }
            var cursors = ["", ""], failures = 0
            func state(_ step: String) -> () -> String {
                { "第 \(round + 1) 轮，\(step)：" + viewers.map { v in
                    "通道\(v.inputOpen ? "已开" : "未开") 已关闭=\(v.closed) 收到音频包=\(v.transport?.stats().audio_packets_received ?? 0) 播放块=\(v.transport?.audioProbe?.observed.buffers ?? 0)"
                }.joined(separator: "；") + "；光标=\(cursors) 失败=\(failures)" }
            }
            for i in viewers.indices {
                let viewer = viewers[i]
                let audio = round == 0 && i == 1
                viewer.onFailure = { _ in failures += 1 }
                viewer.onCursor = { cursors[i] = $0 }
                let offer = try await viewer.offer(codec: "H264", audio: audio, lanInterfaceIP: 0x7F000001)
                precondition(Receiver.hasIPv4HostCandidate(offer, matching: 0x7F000001))
                precondition(offer.contains("m=audio ") == audio)
                let options = MediaTransportOfferOptions(sdp: offer, fps: 30, codec: "H264", audio: audio,
                                                         hostIPs: ["127.0.0.1"], direct: true)
                let answer = try await senders[i].negotiateOffer(options, onNegotiated: nil)
                try await viewer.apply(answer.sdp)
                do {
                    try await viewer.apply(answer.sdp)
                    preconditionFailure("不应接受第二次协商")
                } catch is ViewerError {}
            }
            try await wait(state("等通道打开")) { viewers.allSatisfy { $0.inputOpen } }
            precondition(viewers.allSatisfy { !$0.ready }, "未解码首帧就进入可控状态")
            // 控制端发出“打开通道”就算打开，主机收到后才能发，会晚一点。
            var sent = [false, false]
            try await wait(state("等主机能发消息")) {
                for i in viewers.indices where !sent[i] { sent[i] = senders[i].sendDataChannelText(#"{"type":"cursor-shape","cursor":"text"}"#) }
                return sent == [true, true]
            }
            try await wait(state("等两边光标")) { cursors == ["text", "text"] }
            let first = round % 2, survivor = 1 - first
            let done = viewers[first].transport!.finished
            viewers[first].close()
            viewers[first].close()
            precondition(done.wait(timeout: .now() + 2) == .success)
            precondition(!viewers[first].inputOpen && !viewers[first].ready)
            precondition(senders[survivor].sendDataChannelText(#"{"type":"cursor-shape","cursor":"grab"}"#))
            try await wait(state("等留下的一边光标")) { cursors[survivor] == "grab" }
            precondition(cursors[first] == "text" && failures == 0)
            if round == 0 {
                guard let audio = viewers[survivor].transport?.audioProbe else { preconditionFailure() }
                // 两包间隔超过 100 毫秒，主机会按“声音断过”跳时间戳，接收端重建解码器，每次少 120 帧。
                var stalls = 0, last = DispatchTime.now().uptimeNanoseconds
                for n in 0..<24 {
                    if n == 8 || n == 16 { viewers[survivor].muted.toggle() }
                    let pcm = stereo(n), before = DispatchTime.now().uptimeNanoseconds
                    pcm.withUnsafeBufferPointer { senders[survivor].pushAudioPCM($0, hostTime: 0) }
                    if n > 0, DispatchTime.now().uptimeNanoseconds - last > 100_000_000 { stalls += 1 }
                    last = before
                    // 头两包触发音频引擎启动，机器忙时要几百毫秒；期间积压超过 8 包会按设计丢掉，所以等它启动完再继续。
                    if n == 1 { try await wait(state("等音频引擎启动")) { audio.observed.buffers == 2 } }
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                try await wait(state("等音频收齐")) { audio.observed.buffers == 24 }
                let observed = audio.observed
                let expected = 24 * 960 - 120 * (1 + stalls)
                if !observed.audible || observed.mutedBuffers == 0 || observed.frames < expected {
                    print("真实编码声音没通过：有声=\(observed.audible) 静音块=\(observed.mutedBuffers) 帧=\(observed.frames)/\(expected) 卡顿=\(stalls)")
                    preconditionFailure()
                }
                precondition(viewers[survivor].transport?.stats().audio_packets_received == 24 && failures == 0)
                print("真实主机编码至接收端离线渲染 24/24 包，静音切换通过")
            }
            let finished = viewers[survivor].transport!.finished
            viewers[survivor].close()
            precondition(finished.wait(timeout: .now() + 2) == .success)
        }
        print("双会话交替关闭与销毁 4/4 组通过")
    }

    @MainActor static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0) // 输出到文件时也逐行写出，崩溃后能看出停在哪
        videoAdmission()
        jitter()
        audio()
        audioRecovery()
        try await simultaneous()
        try await NativeImpairment.startupSignals()
        try await NativeImpairment.multipleWindows()
        try await NativeImpairment.singleRepair()
        try await NativeImpairment.loss()
        try await NativeImpairment.bandwidth()
        try await NativeImpairment.outage()
    }
}
