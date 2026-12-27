import AppKit
import CoreMedia
import Foundation
@testable import TailRemote

/// Standalone counterpart to MediaTransportImpairmentTests for the native client.
/// Only loopback ports and synthetic optical frame tags are used.
@MainActor final class NativeImpairment {
    private let sender: TailRTCSession
    private let viewer = Receiver()
    private let view = Desktop(frame: CGRect(x: 0, y: 0, width: 1280, height: 720))
    private let proxy: UDPImpairmentProxy
    private let generator: SyntheticVideoGenerator
    private let fps: Int
    private var frameInterval: Duration { .nanoseconds(1_000_000_000 / fps) }
    private var tags = Set<UInt16>()
    private var lastTag = ContinuousClock.now
    private var nextFrame = ContinuousClock.now
    private var failures = 0
    private var failed: Bool { failures > 0 }

    init(profile: UDPImpairmentProxy.Profile, seed: UInt64, fps: Int = 30,
         generator: SyntheticVideoGenerator = SyntheticVideoGenerator()) throws {
        self.fps = fps
        self.generator = generator
        sender = try TailRTCBackend(useSystemAudioCapture: false).makeSession()
        proxy = try UDPImpairmentProxy(profile: profile, seed: seed)
    }

    private func connect(codec: String = "H264") async throws {
        viewer.onFailure = { [weak self] _ in self?.failures += 1 }
        viewer.display(on: view) { [weak self] image in
            if let id = SyntheticVideoGenerator.frameID(in: image) { self?.tags.insert(id); self?.lastTag = .now }
        }
        let raw = try await viewer.offer(codec: codec, audio: false, lanInterfaceIP: 0x7F000001)
        let offer = MediaTransportOfferOptions(sdp: proxy.rewriteOfferForSender(raw), fps: fps,
            maxBitrateMbps: 25, codec: codec, hostIPs: ["127.0.0.1"], direct: true)
        let answer = try await sender.negotiateOffer(offer, onNegotiated: nil)
        precondition(answer.sdp.contains(" \(codec)/90000"))
        try await viewer.apply(proxy.rewriteAnswerForReceiver(answer.sdp))
        try await NativeReceiverTests.wait { self.viewer.inputOpen || self.failed }
        precondition(!failed && viewer.inputOpen)
        nextFrame = .now
    }

    private func close() {
        viewer.close()
        sender.close()
        proxy.stop()
        view.stop()
    }

    @discardableResult private func push(force: Bool = false) throws -> UInt16 {
        guard let frame = generator.nextTaggedFrame(highEntropy: true) else { throw ViewerError("合成帧创建失败") }
        let now = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 1_000_000_000, method: .default)
        sender.pushVideoFrame(frame.pixelBuffer, timestampNs: now.value, forceKeyFrame: force)
        return frame.frameID
    }

    private func feed(ms: Int, until target: Int = .max) async throws {
        let end = ContinuousClock.now + .milliseconds(ms)
        while ContinuousClock.now < end, tags.count < target {
            precondition(!failed, "网络扰动期间断开连接")
            let now = ContinuousClock.now
            if now >= nextFrame {
                try push()
                nextFrame = max(now, nextFrame + frameInterval)
            }
            try await Task.sleep(until: min(end, nextFrame), clock: .continuous)
        }
    }

    // Exercise the same capture queue as the host without accessing a display.
    static func startupSignals() async throws {
        let run = try NativeImpairment(profile: .cleanLAN, seed: 0xBBEE0069)
        let capture = MediaCapture(transport: run.sender)
        defer { capture.stop(); run.close() }
        try await run.connect(codec: "H265")
        capture.warmStart(width: 1280, height: 720, wideGamut: false)
        guard let frame = run.generator.nextTaggedFrame(highEntropy: true) else {
            throw ViewerError("无法生成启动测试帧")
        }
        let stamp = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()),
                                       timescale: 1_000_000_000, method: .default)
        capture.pushCapturedFrame(frame.pixelBuffer, timestampNs: stamp.value)
        try await NativeReceiverTests.wait { run.viewer.ready && run.tags.contains(frame.frameID) }
        capture.viewerHasPicture()
        let before = await run.sender.stats(includeExtended: true)
        let keys = before["keyFramesEncoded"] as! Int
        precondition(keys >= 1 && run.sender.hasStartupKeyframe)
        let delivered = run.viewer.transport!.stats().frames_received
        for _ in 0..<4 { capture.requestStartupKeyframe() }
        capture.requestKeyframe()
        try await NativeReceiverTests.wait { run.viewer.transport!.stats().frames_received > delivered }
        let after = await run.sender.stats(includeExtended: true)
        precondition(after["keyFramesEncoded"] as? Int == keys + 1 && !run.failed,
                     "首帧就绪通知不应重复发帧，明确补帧请求必须保留")
        run.sender.armKeyFrameAfterDrop()
        precondition(!run.sender.hasStartupKeyframe)
        capture.requestStartupKeyframe()
        try await NativeReceiverTests.wait { run.sender.hasStartupKeyframe }
        let recovered = await run.sender.stats(includeExtended: true)
        precondition(recovered["keyFramesEncoded"] as? Int == keys + 2)
        print("首帧启动、显式补帧和丢弃后的重新请求通过")
    }

    static func multipleWindows() async throws {
        // All windows share one sequence of optical tags, so a frame routed to
        // the wrong receiver cannot pass a per-window frame count check.
        let source = SyntheticVideoGenerator(width: 640, height: 360)
        let codecs = ["H265", "H264", "H264"]
        let shapes = ["text", "grab", "pointer"]
        var windows = [NativeImpairment]()
        defer { for item in windows where !item.viewer.closed { item.close() } }
        var sent = Array(repeating: Set<UInt16>(), count: codecs.count)
        var cursors = Array(repeating: "", count: codecs.count)
        var hostInputs = Set<Int>()
        for i in codecs.indices {
            let run = try NativeImpairment(profile: .init(oneWayDelayMs: i == 1 ? 40 : 0),
                                           seed: UInt64(0xBBEE0040 + i), generator: source)
            windows.append(run)
            run.viewer.onCursor = { cursors[i] = $0 }
            run.sender.onDataChannelOpen = { if $0 == "input" { hostInputs.insert(i) } }
            try await run.connect(codec: codecs[i])
        }
        // The viewer reports its own OPEN before the host receives it. Wait
        // for both sides before sending a host-to-viewer cursor message.
        try await NativeReceiverTests.wait { hostInputs.count == windows.count }
        // Keep the delayed stream alive while closing both other windows.
        let order = [2, 0, 1]
        for phase in order.indices {
            let live = order[phase...]
            let before = windows.map { $0.tags.count }
            let previous = sent
            let started = ContinuousClock.now
            for i in live {
                let shape = shapes[(i + phase) % shapes.count]
                precondition(windows[i].sender.sendDataChannelText(#"{"type":"cursor-shape","cursor":"\#(shape)"}"#))
            }
            for n in 0..<42 {
                if phase == 0 && n == 17 { windows[1].proxy.dropNextNewVideoRTPTimestamp(count: 1) }
                for i in live {
                    let tag = try windows[i].push(force: phase == 0 && n == 0)
                    let unique = sent[i].insert(tag).inserted
                    precondition(unique)
                }
                try await Task.sleep(nanoseconds: 33_333_333)
            }
            // Exclude any in-flight pictures from the preceding phase.
            let counts = windows.indices.map { windows[$0].tags.intersection(sent[$0].subtracting(previous[$0])).count }
            // 断言失败会直接退出，先把数值写出来。
            print("多窗口数值 第 \(phase) 段 在用 \(Array(live)) 用时 \(ContinuousClock.now - started)")
            for (i, run) in windows.enumerated() {
                let s = run.viewer.transport?.stats()
                print("  窗口 \(i) \(codecs[i]) ready=\(run.viewer.ready) inputOpen=\(run.viewer.inputOpen) 新画面=\(counts[i]) failed=\(run.failed) closed=\(run.viewer.closed) 累计画面=\(run.tags.count) 收帧=\(s?.frames_received ?? 0) 弃帧=\(s?.frames_dropped ?? 0) NACK=\(s?.nacks_sent ?? 0) PLI=\(s?.plis_sent ?? 0) 丢包=\(s?.packets_lost ?? 0) 最后一帧距今=\(ContinuousClock.now - run.lastTag)")
            }
            fflush(stdout)
            for (i, run) in windows.enumerated() {
                precondition(!run.failed && run.tags.isSubset(of: sent[i]), "多窗口画面归属错误")
                if live.contains(i) {
                    precondition(run.viewer.ready && run.viewer.inputOpen && counts[i] >= 30, "活动窗口没有继续出帧")
                    precondition(cursors[i] == shapes[(i + phase) % shapes.count], "光标没有到达正确窗口")
                } else {
                    precondition(run.viewer.closed && !run.viewer.inputOpen && run.tags.count == before[i])
                }
            }
            if phase == 0 {
                let stats = windows[1].viewer.transport!.stats()
                precondition(windows[1].proxy.snapshotMetrics().lastBurstDroppedCount == 1)
                precondition(stats.nacks_sent > 0 && stats.packets_lost == 0)
            }
            print("多窗口 \(live.count) 路，新画面 \(counts)，光标和画面归属通过")
            fflush(stdout)
            let closing = windows[order[phase]]
            let done = closing.viewer.transport!.finished
            closing.close()
            precondition(done.wait(timeout: .now() + 2) == .success)
        }
    }

    static func singleRepair() async throws {
        // A single RTX can unblock several reference pictures in one I/O
        // callback burst. Verify delivery past the C/Swift boundary as well.
        let run = try NativeImpairment(profile: .init(oneWayDelayMs: 40), seed: 0xBBEE0017, fps: 60)
        defer { run.close() }
        try await run.connect()
        try await run.feed(ms: 3_000, until: 35)
        precondition(run.viewer.ready && run.tags.count >= 35)
        let peer = run.viewer.transport!
        for round in 1...3 {
            let before = peer.stats()
            let count = run.tags.count
            let gateDrops = peer.videoProbe.dropped
            run.proxy.dropNextNewVideoRTPTimestamp(count: 1)
            try await run.feed(ms: 1_000)
            let after = peer.stats()
            let newTags = run.tags.count - count
            let drops = peer.videoProbe.dropped - gateDrops
            let wait = after.frames_dropped - before.frames_dropped
            let pli = after.plis_sent - before.plis_sent
            let nack = after.nacks_sent - before.nacks_sent
            print("60 fps 单包修复第 \(round) 轮，独立帧 \(newTags)，NACK \(nack)，入口丢弃 \(drops)，等关键帧丢弃 \(wait)，额外 PLI \(pli)")
            fflush(stdout)
            precondition(run.proxy.snapshotMetrics().lastBurstDroppedCount == 1 && nack > 0)
            precondition(after.packets_lost == before.packets_lost && !run.failed)
            precondition(newTags >= 25 && drops == 0 && wait == 0 && pli == 0)
        }
    }

    static func loss() async throws {
        var profile = UDPImpairmentProxy.Profile(oneWayDelayMs: 40, jitterMs: 5, lossRate: 0.03)
        let run = try NativeImpairment(profile: profile, seed: 0xBEEF_0005)
        defer { run.close() }
        try await run.connect()
        try await run.feed(ms: 4_000, until: 15)
        precondition(run.tags.count >= 15 && run.viewer.ready, "初始丢包后未收到足够画面")
        profile.lossRate = 0
        run.proxy.updateProfile(profile)
        try await Task.sleep(for: .milliseconds(310))
        let before = await run.sender.stats(includeExtended: true)
        run.proxy.dropNextNewVideoRTPTimestamp(count: 18)
        try run.push(force: true)
        run.nextFrame = .now + run.frameInterval
        try await run.feed(ms: 400)
        let target = run.tags.count + 25
        try await run.feed(ms: 4_000, until: target)
        let after = await run.sender.stats(includeExtended: true)
        let metrics = run.proxy.snapshotMetrics()
        func delta(_ key: String) -> Int { (after[key] as? Int ?? 0) - (before[key] as? Int ?? 0) }
        let feedback = delta("nackCount") + delta("pliCount") + delta("retransmittedPacketsSent")
        print("原生弱网，80 ms RTT、3% 丢包，随机丢 \(metrics.packetsDroppedRandomForward) 包，突发丢 \(metrics.lastBurstDroppedCount) 包，恢复后收到 \(run.tags.count - target + 25) 个不同帧，反馈和重传 \(feedback)")
        precondition(metrics.packetsDroppedRandomForward > 0 && metrics.lastBurstDroppedCount >= 2)
        precondition(metrics.lastBurstDroppedRTPTimestamp != nil && metrics.lastBurstDroppedSSRC != nil)
        precondition(feedback > 0 && delta("keyFramesEncoded") > 0 && run.tags.count >= target)
        precondition(!run.failed && run.viewer.ready)
    }

    static func outage() async throws {
        // Exercise the real timers. Keep the sockets open so a local ICMP or
        // a graceful close cannot make the silent-path check pass early.
        let run = try NativeImpairment(profile: .cleanLAN, seed: 0xBEEF_0007)
        defer { run.close() }
        try await run.connect()
        try await run.feed(ms: 2_500, until: 10)
        precondition(run.viewer.ready && run.tags.count >= 10)
        let blackout = UDPImpairmentProxy.Profile(lossRate: 1, lossMediaOnly: false)
        run.proxy.updateProfile(blackout)
        try await run.feed(ms: 300)
        let target = run.tags.count + 12
        run.proxy.updateProfile(.cleanLAN)
        try await run.feed(ms: 4_000, until: target)
        precondition(run.proxy.snapshotMetrics().packetsDroppedRandomForward > 0)
        precondition(run.viewer.ready && run.tags.count >= target && !run.failed)

        let done = run.viewer.transport!.finished
        let start = ContinuousClock.now
        run.proxy.updateProfile(blackout)
        while !run.failed && ContinuousClock.now < start + .seconds(20) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let elapsed = start.duration(to: .now)
        precondition(elapsed >= .seconds(13) && elapsed < .seconds(20))
        precondition(run.failures == 1 && run.viewer.closed && !run.viewer.inputOpen && !run.viewer.ready)
        precondition(done.wait(timeout: .now() + 2) == .success)

        // Explicitly start a new session. Never reconnect a remote desktop
        // automatically after the owner has disconnected it.
        let replacement = try NativeImpairment(profile: .cleanLAN, seed: 0xBEEF_0008)
        defer { replacement.close() }
        try await replacement.connect()
        try await replacement.feed(ms: 3_000, until: 12)
        precondition(replacement.viewer.ready && replacement.viewer.inputOpen && replacement.tags.count >= 12)
        precondition(!replacement.failed && run.failures == 1 && run.viewer.closed)
        print("断网测试通过，短时全丢恢复，静默 \(elapsed) 后仅通知一次，重建会话收到 12 帧")
    }

    private struct Phase {
        var minBps = Double.infinity, maxBps = 0.0
        var offered = 0.0, received = 0.0, fps = 0.0
        var longestFreeze = 0
    }

    private func phase(settle: Int, measure: Int, recover: Bool = false) async throws -> Phase {
        var phase = Phase()
        var frozen = 0
        func tick() async throws -> Double {
            let previous = tags.count
            try await feed(ms: 250)
            let sample = await sender.stats(includeExtended: true)
            let bps = (sample["availableOutgoingBitrate"] as? Double) ?? 0
            if bps > 0 {
                phase.minBps = min(phase.minBps, bps)
                phase.maxBps = max(phase.maxBps, bps)
            }
            frozen = previous == tags.count ? frozen + 1 : 0
            phase.longestFreeze = max(phase.longestFreeze, frozen)
            return bps
        }
        for i in 1...(recover ? 32 : settle) {
            let available = try await tick()
            if i >= settle && (!recover || available >= 3_000_000) { break }
        }
        let start = ProcessInfo.processInfo.systemUptime
        let initial = proxy.snapshotMetrics().senderToReceiverPrimaryVideoBytes
        let received = viewer.transport!.stats().video_bytes_received
        let count = tags.count
        for _ in 0..<measure { _ = try await tick() }
        let duration = ProcessInfo.processInfo.systemUptime - start
        phase.offered = Double(proxy.snapshotMetrics().senderToReceiverPrimaryVideoBytes - initial) * 8e-6 / duration
        phase.received = Double(viewer.transport!.stats().video_bytes_received - received) * 8e-6 / duration
        phase.fps = Double(tags.count - count) / duration
        return phase
    }

    static func bandwidth() async throws {
        var profile = UDPImpairmentProxy.Profile(oneWayDelayMs: 10, jitterMs: 1, forwardBandwidthMbps: 20)
        // 30 帧只需要约 2.4 Mbps，离 2 Mbps 太近，放开限速后看不出回升；40 帧约 3.2 Mbps。
        let run = try NativeImpairment(profile: profile, seed: 0xBEEF_0006, fps: 40)
        defer { run.close() }
        try await run.connect()
        let a = try await run.phase(settle: 4, measure: 8)
        profile.forwardBandwidthMbps = 2
        run.proxy.updateProfile(profile)
        let b = try await run.phase(settle: 8, measure: 10)
        profile.forwardBandwidthMbps = 10
        run.proxy.updateProfile(profile)
        let c = try await run.phase(settle: 8, measure: 10, recover: true)
        for (cap, p) in zip([20, 2, 10], [a, b, c]) {
            print(String(format: "带宽 %d Mbps，估计 %.2f…%.2f，发送 %.2f，接收 %.2f，独立帧 %.1f fps，最长连续停顿 %d 个 250 ms 周期",
                         cap, p.minBps / 1e6, p.maxBps / 1e6, p.offered, p.received, p.fps, p.longestFreeze))
        }
        fflush(stdout)
        // 优化编译时断言不带说明，先写出没过的每一条。
        var passed = !run.failed
        if run.failed { print("带宽测试没通过：途中断开") }
        func check(_ name: String, _ value: Double, _ ok: (Double, Double) -> Bool, _ limit: Double) {
            if !ok(value, limit) { print("带宽测试没通过：\(name)，实际 \(value)，门槛 \(limit)"); passed = false }
        }
        check("20 Mbps 估计最高", a.maxBps, >, 2_500_000)
        check("2 Mbps 估计最低", b.minBps, <, min(2_000_000, a.maxBps * 0.75))
        check("10 Mbps 估计最高", c.maxBps, >, max(2_000_000, b.minBps * 1.25))
        for (name, metric) in [("发送", \Phase.offered), ("接收", \Phase.received)] {
            let high = a[keyPath: metric], low = b[keyPath: metric], up = c[keyPath: metric]
            check("20 Mbps \(name)", high, >, 2)
            check("2 Mbps \(name)", low, <, min(2.2, high * 0.85))
            check("10 Mbps \(name)", up, >, max(2, low * 1.25))
        }
        for (cap, p, fps, freeze) in [(20, a, 15.0, 2), (2, b, 10, 3), (10, c, 10, 3)] {
            check("\(cap) Mbps 帧率", p.fps, >=, fps)
            check("\(cap) Mbps 连续停顿", Double(p.longestFreeze), <=, Double(freeze))
        }
        precondition(passed)
    }
}
