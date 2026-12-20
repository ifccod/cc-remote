import AppKit
import Foundation
import CoreMedia
import CoreVideo
import CryptoKit
@testable import TailRemote

// 只连接进程内的 TailRTC，使用合成画面，只解析输入，不向系统派发事件。
@main struct Loopback {
    @MainActor static func main() async throws {
        let link = try Endpoint("HTTP://127.0.0.1:7444/T/ABCDEF", code: "")
        precondition(link.origin.absoluteString == "http://127.0.0.1:7444" && link.token == "ABCDEF")
        let bare = try Endpoint("127.0.0.1", code: "123456")
        precondition(bare.origin == link.origin && bare.token == "123456")
        precondition((try? Endpoint("http://a:b@localhost/", code: "")) == nil)
        let display = Display(id: "1", name: "test", pixelWidth: 5120, pixelHeight: 2880, refreshRate: 60, isVirtual: false, primary: true, modeStatus: nil, actualScale: nil)
        precondition(display.limit(1) == ["maxWidth": 2560, "maxHeight": 1440])
        precondition(display.limit(2) == ["maxWidth": 1920, "maxHeight": 1080])
        let node = TSAccess.Node(dictionary: ["ID": "peer", "DNSName": "peer.example.ts.net.",
            "OS": "macOS", "Online": true, "TailscaleIPs": ["100.64.0.2", "fd7a:115c:a1e0::2"]])!
        let access = TSAccess(url: URL(string: "https://host.example.ts.net:7443")!,
            addresses: ["fd7a:115c:a1e0::1", "100.64.0.1"], peers: [node])
        let linkFromPeer = try access.cachedLink(from: "fd7a:115c:a1e0::2")
        precondition(linkFromPeer?.hostIPs == ["100.64.0.1"])
        precondition((try? TSAccess.Link(hostIPs: ["fd7a:115c:a1e0::1"], viewer: node)) == nil)
        Viewer.checkLayout()
        for (local, remote, address, path) in [("host", "host", "192.168.1.2", "局域网直连"), ("host", "host", "100.100.1.1", "Tailscale 隧道"),
            ("host", "host", "203.0.113.5", "IPv4 直连"), ("srflx", "prflx", "203.0.113.5", "IPv4 打洞"), ("host", "relay", "10.0.0.1", "TURN 中继"),
            ("host", "host", "fd7a::1", "未知"), ("host", nil, nil, "未知")] {
            precondition(LinkStats.path(local: local, remote: remote, remoteAddress: address) == path, "媒体路径归类错误 \(path)")
        }
        let statsEntries: (Double, Double, Double) -> [String: LinkStats.Entry] = { bytes, received, lost in [
            "T": ("transport", ["selectedCandidatePairId": "P"]),
            "P": ("candidate-pair", ["localCandidateId": "L", "remoteCandidateId": "R", "currentRoundTripTime": 0.0124]),
            "L": ("local-candidate", ["candidateType": "host"]), "R": ("remote-candidate", ["candidateType": "host", "address": "192.168.1.2"]),
            "V": ("inbound-rtp", ["kind": "video", "bytesReceived": NSNumber(value: bytes), "packetsReceived": NSNumber(value: received), "packetsLost": NSNumber(value: lost)])] }
        precondition(Receiver.cursorShape(#"{"type":"cursor-shape","cursor":"text"}"#) == "text" && Receiver.cursorShape("video-ready") == nil
            && Receiver.cursorShape(#"{"type":"other","cursor":"text"}"#) == nil, "光标消息解析错误")
        precondition(Desktop.cursor("text") == .iBeam && Desktop.cursor("ew-resize") == .resizeLeftRight && Desktop.cursor("unknown") == .arrow, "光标映射错误")
        let pb = NSPasteboard(name: NSPasteboard.Name("cc-remote-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents(); pb.setString("hello", forType: .string)
        precondition(ClipboardSync.shareableText(pb) == "hello", "剪贴板文本读取错误")
        pb.clearContents(); pb.setString("secret", forType: .string); pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        precondition(ClipboardSync.shareableText(pb) == nil, "敏感剪贴板内容不应同步")
        let syncTest = ClipboardSync(api: HostAPI(URL(string: "http://127.0.0.1:9")!), pasteboard: pb)
        syncTest.accept("from-remote")
        precondition(pb.string(forType: .string) == "from-remote", "远端剪贴板未写入本机")
        var signedRequest = URLRequest(url: URL(string: "https://host.example.ts.net:7443/api/status")!)
        signedRequest.httpMethod = "GET"
        signedRequest.setValue("https://host.example.ts.net:7443", forHTTPHeaderField: "Origin")
        signedRequest.setValue("device", forHTTPHeaderField: "X-TailRemote-Device-ID")
        signedRequest.setValue("123", forHTTPHeaderField: "X-TailRemote-Device-Timestamp")
        signedRequest.setValue("nonce", forHTTPHeaderField: "X-TailRemote-Device-Nonce")
        signedRequest.setValue("sig", forHTTPHeaderField: "X-TailRemote-Device-Signature")
        signedRequest.setValue("digest", forHTTPHeaderField: "X-TailRemote-Body-SHA256")
        signedRequest.setValue("bad\r\nX-Injected: yes", forHTTPHeaderField: "X-TailRemote-Bad")
        let curlArgs = try Tailnet.curlArguments(signedRequest, address: "100.64.0.2")
        for header in ["X-TailRemote-Device-ID: device", "X-TailRemote-Device-Timestamp: 123",
                       "X-TailRemote-Device-Nonce: nonce", "X-TailRemote-Device-Signature: sig",
                       "X-TailRemote-Body-SHA256: digest"] {
            precondition(curlArgs.contains(header), "Tailscale 请求漏转发 (header)")
        }
        precondition(!curlArgs.contains { $0.contains("X-TailRemote-Bad") }, "Tailscale 请求接受了 CR/LF 头")
        let signingKey = Curve25519.Signing.PrivateKey()
        let offerSDP = "v=0\r\na=ice-ufrag:offer\r\n"
        let answerSDP = "v=0\r\na=fingerprint:sha-256 AA:BB:CC\r\n"
        let sessionID = "session"
        let nonce = "request-nonce"
        let offerHash = SHA256.hash(data: Data(offerSDP.utf8)).map { String(format: "%02x", $0) }.joined()
        let answerHash = SHA256.hash(data: Data(answerSDP.utf8)).map { String(format: "%02x", $0) }.joined()
        let signatureMessage = Data("cc-offer-answer-v1\n\(sessionID)\n\(offerHash)\n\(answerHash)\n\(nonce)".utf8)
        let signature = try signingKey.signature(for: signatureMessage).base64EncodedString()
        try HostAPI.verifyHostIdentitySignature(publicKey: signingKey.publicKey.rawRepresentation,
                                                sessionID: sessionID, offerSDP: offerSDP, answerSDP: answerSDP,
                                                signature: signature, requestNonce: nonce)
        func rejects(_ answer: String, _ requestNonce: String = nonce) -> Bool {
            do {
                try HostAPI.verifyHostIdentitySignature(publicKey: signingKey.publicKey.rawRepresentation,
                                                        sessionID: sessionID, offerSDP: offerSDP, answerSDP: answer,
                                                        signature: signature, requestNonce: requestNonce)
                return false
            } catch { return true }
        }
        precondition(rejects(answerSDP + "a=fingerprint:sha-256 00:11:22\r\n"), "不同 SDP 指纹未被拒绝")
        precondition(rejects(answerSDP + "a=candidate:1 1 udp 1 192.0.2.1 5000 typ host\r\n"), "被篡改的 SDP 未被拒绝")
        precondition(rejects(answerSDP, "other-nonce"), "不同 nonce 未被拒绝")
        let hostStats = HostStats(["captureFPS": 119.6, "encodedFPS": 118, "networkPath": "relay:hkg"])
        precondition(hostStats.captureFPS == 120 && hostStats.encodedFPS == 118 && hostStats.tailscale == "Tailscale DERP 中继（hkg）")
        precondition(HostStats(["fps": 60, "networkPath": "direct"]).tailscale == "Tailscale 直连" && HostStats([:]).captureFPS == nil)
        let degraded = try JSONDecoder().decode(Display.self, from: Data(#"{"id":"9","name":"v","pixelWidth":1710,"pixelHeight":1074,"modeStatus":"degraded","actualScale":1}"#.utf8))
        precondition(degraded.degradedNote == "  ⚠ 当前 1×，未达所选倍率" && display.degradedNote == nil, "虚拟屏降级提示错误")
        let first = LinkStats(statsEntries(1_000_000, 900, 0), at: 10, previous: nil)
        precondition(first.path == "局域网直连" && first.rttMs == 12 && first.mbps == nil && first.lossPercent == nil)
        let second = LinkStats(statsEntries(3_500_000, 1890, 10), at: 12, previous: first)
        precondition(second.mbps == 10 && second.lossPercent == 1, "码率或丢包计算错误")
        precondition(LinkStats(statsEntries(10, 1, 0), at: 13, previous: second).mbps == nil, "重连后计数回退应显示未知")
        let view = Desktop(frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let source = CGSize(width: 1280, height: 720)
        precondition(Desktop.fitted(source, in: view.bounds, fill: false) == CGRect(x: 0, y: 45, width: 1440, height: 810))
        precondition(Desktop.fitted(source, in: view.bounds, fill: true) == CGRect(x: -80, y: 0, width: 1600, height: 900))
        var capture = ""
        view.captureChanged = { capture = $0 }
        view.releaseControl(pause: true)
        view.stop(keepPause: true)
        precondition(capture.contains("点击画面恢复"))
        view.stop()
        precondition(capture == "本机控制")
        let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: config) }
        let screens = PlatformDisplays(settingsURL: config)
        screens.applyVirtualHook = { _, _, _ in }
        for hz in [60, 90, 120] {
            try await screens.setVirtual(width: 1440, height: 900, hiDPI: true, refreshRate: hz)
            let saved = SettingsStore.readDictionary(from: config)["virtualDisplay"] as? [String: Any]
            precondition(saved?["refreshRate"] as? Int == hz)
        }
        do {
            try await screens.setVirtual(width: 1440, height: 900, hiDPI: true, refreshRate: 180)
            preconditionFailure("刷新率校验失效")
        } catch let error as PlatformError { precondition(error.status == 400) }
        var attempts = 0
        screens.applyVirtualHook = { width, height, retina in
            precondition(width == 1440 && height == 900 && retina)
            attempts += 1
            if attempts == 1 { throw PlatformError("模拟休眠时恢复失败") }
        }
        do {
            try await screens.restoreVirtual()
            preconditionFailure("应返回首次恢复错误")
        } catch is PlatformError {}
        try await screens.restoreVirtual()
        screens.virtualDisplayIDProvider = { 42 }
        try await screens.restoreVirtual()
        precondition(attempts == 2)
        screens.virtualDisplayIDProvider = nil
        try screens.removeVirtual()
        try await screens.restoreVirtual()
        precondition(attempts == 2)
        print("离屏窗口布局、缩放、临时虚拟屏配置与恢复重试通过")
        let backend = TailRTCBackend(useSystemAudioCapture: false)
        let native = ProcessInfo.processInfo.environment["CC_NATIVE_H264"] == "1"
        let benchmark = ProcessInfo.processInfo.environment["CC_BENCHMARK"] == "1"
        let targetFrames = benchmark ? 180 : 30
        for codec in (native ? ["H264"] : ["H265", "H264"]) {
            let start = DispatchTime.now().uptimeNanoseconds
            var captures = [UInt16: (UInt64, [UInt8])](), latencies = [Double](), arrivals = [UInt64]()
            var squaredError = 0.0, sampleCount = 0, pushed = 0
            let sender = try backend.makeSession()
            let receiver = Receiver()
            defer { receiver.close(); sender.close() }
            let input = RemoteInput()
            input.inputFeatures = ["wheel-phase", "rotate", "smart-zoom"]
            input.send = { receiver.send($0, hover: $1) }
            var frames = 0, sent = false, cursor = ""
            let collector = Messages()
            sender.onDataChannelMessage = { data in collector.add(data) }
            let trace = benchmark ? Receiver.CadenceTrace(capacity: targetFrames + 64) : nil
            receiver.display(on: view, trace: trace) { image in
                precondition(CVPixelBufferGetWidth(image) == 1280 && CVPixelBufferGetHeight(image) == 720)
                if benchmark {
                    let now = DispatchTime.now().uptimeNanoseconds
                    arrivals.append(now)
                    if let id = SyntheticVideoGenerator.frameID(in: image), let (sentAt, source) = captures.removeValue(forKey: id) {
                        latencies.append(Double(now - sentAt) / 1e6)
                        let decoded = Self.sampleLuma(image)
                        precondition(decoded.count == source.count)
                        for (a, b) in zip(source, decoded) {
                            let delta = Double(a) - Double(b)
                            squaredError += delta * delta
                        }
                        sampleCount += decoded.count
                    }
                }
                frames += 1
            }
            receiver.onFailure = { print($0) }
            receiver.onCursor = { cursor = $0 }
            let offer = try await receiver.offer(codec: codec, audio: false)
            let offerDone = DispatchTime.now().uptimeNanoseconds
            precondition(!offer.contains("IN IP6") && offer == Receiver.ipv4SDP(offer))
            do {
                try await receiver.apply("v=0\r\na=candidate:1 1 udp 1 2001:db8::1 54321 typ host\r\n")
                preconditionFailure("只有 IPv6 候选时应拒绝连接")
            } catch let error as ViewerError { precondition(error.message.contains("IPv4")) }
            let options = MediaTransportOfferOptions(sdp: offer, fps: 60, codec: codec, preferredCodec: codec, hostIPs: ["127.0.0.1"], direct: true)
            let answer = try await sender.negotiateOffer(options, onNegotiated: nil)
            guard answer.sdp.contains(" \(codec)/90000") else { throw ViewerError("协商失败 \(codec)") }
            try await receiver.apply(answer.sdp)
            let generator = SyntheticVideoGenerator(width: 1280, height: 720)
            var nextFrame = DispatchTime.now().uptimeNanoseconds
            for n in 0..<360 {
                if let frame = generator.nextTaggedFrame(highEntropy: benchmark) {
                    let now = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 1_000_000_000, method: .default).value
                    if benchmark {
                        pushed += 1
                        let luma = Self.sampleLuma(frame.pixelBuffer)
                        captures[frame.frameID] = (DispatchTime.now().uptimeNanoseconds, luma)
                    }
                    sender.pushVideoFrame(frame.pixelBuffer, timestampNs: now, forceKeyFrame: n % 30 == 0)
                }
                if receiver.ready && !sent {
                    input.key(55, down: true, mods: 8)
                    input.key(8, down: true, mods: 8)
                    input.pointer(CGPoint(x: 0.5, y: 1), mods: 0, button: 2, down: true)
                    input.scroll(dx: 2, dy: -3, pixels: true, mods: 0)
                    input.release()
                    input.release()
                    input.perform(.missionControl)
                    input.perform(.showDesktop)
                    _ = sender.sendDataChannelText(#"{"type":"cursor-shape","cursor":"text"}"#)
                    sent = true
                }
                if frames >= targetFrames && collector.valid && cursor == "text" { break }
                // 固定 60 Hz 输入；生成图案、抽样和编码提交不额外占用下一帧的周期。
                if benchmark {
                    let now = DispatchTime.now().uptimeNanoseconds
                    nextFrame = max(now, nextFrame + 16_666_667)
                    if nextFrame > now { try await Task.sleep(nanoseconds: nextFrame - now) }
                } else { try await Task.sleep(nanoseconds: 16_666_667) }
            }
            #if DECODER_PROBE
            let decoded = ReceiverVideoDecoderFactory.nativeH264Frames
            print("自研 H.264 路径解码 \(decoded) 帧")
            precondition(native ? decoded >= 30 : decoded == 0)
            #endif
            precondition(view.resolution == "1280×720")
            let sample = await receiver.linkStats(previous: nil)
            let later = await receiver.linkStats(previous: sample)
            print("\(codec) 媒体路径 \(later?.path ?? "无")，RTT \(later?.rttMs.map(String.init) ?? "无") ms")
            precondition(later?.path == "本机回环" && later?.mbps != nil, "回环链路统计不可用")
            receiver.stopRendering()
            view.stop()
            print("\(codec) 1280×720，收到 \(frames) 帧，输入及释放校验 \(collector.valid)")
            if benchmark, let first = arrivals.first {
                let totalDecoded = receiver.takeFrameCount()
                let coldFrames = 30
                let decodeStamps = trace?.decodeTimestamps ?? []
                let enqueueStamps = trace?.enqueueTimestamps ?? []
                let busyDrops = trace?.rendererBusyDrops ?? 0
                let sampleFails = trace?.sampleFailures ?? 0
                let coalesced = trace?.mainThreadCoalesced ?? 0
                precondition(decodeStamps.count <= totalDecoded, "解码入口时间戳数量超过总解码数")
                if #available(macOS 14, *) {
                    precondition(enqueueStamps.count + busyDrops + sampleFails == decodeStamps.count, "后台入队分流计数未守恒")
                    precondition(arrivals.count + coalesced <= enqueueStamps.count, "主线程回调与合并计数超过后台入队数")
                }
                func percentile(_ sorted: [Double], _ p: Double) -> Double? {
                    guard !sorted.isEmpty else { return nil }
                    return sorted[Int((Double(sorted.count - 1) * p).rounded())]
                }
                func gapP95(_ stamps: ArraySlice<UInt64>) -> Double? {
                    guard stamps.count >= 2 else { return nil }
                    let sorted = zip(stamps, stamps.dropFirst()).map { $1 >= $0 ? Double($1 - $0) / 1e6 : 0 }.sorted()
                    return percentile(sorted, 0.95)
                }
                func fmt1(_ value: Double?) -> String {
                    value.map { String(format: "%.1f", $0) } ?? "无"
                }
                print("送入编码 \(pushed) 帧，解码入口 \(decodeStamps.count) 帧，后台入队 \(enqueueStamps.count) 帧，渲染忙丢弃 \(busyDrops) 帧，采样失败 \(sampleFails) 帧，主线程合并 \(coalesced) 帧，主线程回调 \(arrivals.count) 帧（离屏视图无物理显示扫描，以上入队/回调均不代表物理上屏）")
                precondition(latencies.count >= targetFrames / 2, "有效帧编号样本不足")
                precondition(sampleCount > 0)
                let psnr = 10 * log10(255.0 * 255.0 * Double(sampleCount) / max(1, squaredError))
                let allLat = latencies.sorted()
                let coldLat = latencies.prefix(coldFrames).sorted()
                let steadyLat = latencies.dropFirst(coldFrames).sorted()
                let offerMs = String(format: "%.1f", Double(offerDone - start) / 1e6)
                let firstMs = String(format: "%.1f", Double(first - start) / 1e6)
                let psnrStr = String(format: "%.2f", psnr)
                print("回环测量 \(codec) offer=\(offerMs) 首帧=\(firstMs) 主线程回调时延 p50/p95/p99 全量=\(fmt1(percentile(allLat, 0.50)))/\(fmt1(percentile(allLat, 0.95)))/\(fmt1(percentile(allLat, 0.99))) 前\(coldFrames)=\(fmt1(percentile(coldLat, 0.50)))/\(fmt1(percentile(coldLat, 0.95)))/\(fmt1(percentile(coldLat, 0.99))) 稳态=\(fmt1(percentile(steadyLat, 0.50)))/\(fmt1(percentile(steadyLat, 0.95)))/\(fmt1(percentile(steadyLat, 0.99))) ms Y-PSNR=\(psnrStr) dB 样本=\(latencies.count)")
                print("分阶段间隔 p95(全量/前\(coldFrames)/稳态) \(codec) 解码入口=\(fmt1(gapP95(decodeStamps[...])))/\(fmt1(gapP95(decodeStamps.prefix(coldFrames))))/\(fmt1(gapP95(decodeStamps.dropFirst(coldFrames)))) ms 后台入队=\(fmt1(gapP95(enqueueStamps[...])))/\(fmt1(gapP95(enqueueStamps.prefix(coldFrames))))/\(fmt1(gapP95(enqueueStamps.dropFirst(coldFrames)))) ms 主线程回调=\(fmt1(gapP95(arrivals[...])))/\(fmt1(gapP95(arrivals.prefix(coldFrames))))/\(fmt1(gapP95(arrivals.dropFirst(coldFrames)))) ms")
            }
            guard frames >= targetFrames, collector.valid, cursor == "text" else { throw ViewerError("回环检查未通过，光标 \(cursor)") }
        }
    }

    // 使用固定的非整块步长采样亮度，避开顶端帧号区域，不持有编码器的缓冲区。
    private static func sampleLuma(_ image: CVPixelBuffer) -> [UInt8] {
        precondition(CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self)
        let pitch = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let full = CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        var samples = [UInt8]()
        for y in stride(from: 16, to: CVPixelBufferGetHeightOfPlane(image, 0), by: 17) {
            for x in stride(from: 0, to: CVPixelBufferGetWidthOfPlane(image, 0), by: 17) {
                let v = base[y * pitch + x]
                samples.append(full ? UInt8(16 + (Int(v) * 219 + 127) / 255) : v)
            }
        }
        return samples
    }
}

private final class Messages: @unchecked Sendable {
    private let lock = NSLock()
    private var events = [BinaryInputFrame]()
    private var ack = false
    func add(_ data: Data) {
        lock.withLock {
            if data == Data("video-ready".utf8) { ack = true }
            if let event = BinaryInputFrame.decode(data) { events.append(event) }
        }
    }
    var valid: Bool {
        lock.withLock {
            let actions: [BinaryInputFrame] = [
                .key(down: true, modifiers: 2, isRepeat: false, code: "ControlLeft"),
                .key(down: true, modifiers: 2, isRepeat: false, code: "ArrowUp"),
                .key(down: false, modifiers: 2, isRepeat: false, code: "ArrowUp"),
                .key(down: false, modifiers: 0, isRepeat: false, code: "ControlLeft"),
                .key(down: true, modifiers: 0, isRepeat: false, code: "F11"),
                .key(down: false, modifiers: 0, isRepeat: false, code: "F11")
            ]
            return ack && events.count == 7 + actions.count && events.suffix(actions.count).elementsEqual(actions) &&
            events.contains(.key(down: true, modifiers: 8, isRepeat: false, code: "KeyC")) &&
            events.contains(.key(down: false, modifiers: 0, isRepeat: false, code: "KeyC")) &&
            events.contains(.key(down: false, modifiers: 0, isRepeat: false, code: "MetaLeft")) &&
            events.contains(.mouseButton(down: false, modifiers: 0, button: 2, x: 32768, y: 65535, seq: 2)) &&
            events.contains(.wheelExtended(modifiers: 0, isPixel: true, hasCoords: true, continuous: false,
                                           phase: 0, momentum: 0, x: 32768, y: 65535, dx: -2, dy: 3))
        }
    }
}
