import AppKit
import Foundation
import CoreMedia
import CoreVideo
import CryptoKit
@testable import TailRemote

// 只连接进程内的 TailRTC，使用合成画面，只解析输入，不向系统派发事件。
@main struct Loopback {
    @MainActor static func checkDirectLinks() async throws {
        // No stored user settings, pairing record, screen capture or real device.
        let emptyWebRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let server = HostHTTPServer(webRoot: emptyWebRoot, port: 0, handler: { req in
            precondition(req.direct && !req.local && req.clientIP == "127.0.0.1")
            return try .json(["platform": "macos", "displays": [
                ["id": "test", "name": "Synthetic", "pixelWidth": 640, "pixelHeight": 360]
            ]])
        }, createUpload: { _, _, _, _, _, _ in throw PlatformError("Unused", status: 500) },
           downloadLookup: { _ in nil })
        do {
            let token = "AB2D34"
            let port = try await server.startLoopbackDirectForTesting(token: token)
            let ip = "127.0.0.1"
            for raw in [DirectNetwork.shareURL(ip: ip, port: port, token: token),
                        DirectNetwork.qrURL(ip: ip, port: port, token: token),
                        DirectNetwork.baseURL(ip: ip, port: port) + "/?token=" + token] {
                let link = try Endpoint(raw, code: "OLD123")
                let api = HostAPI(link.origin)
                let host = try await api.load(link.token)
                precondition(host.platform == "macos" && host.displays.count == 1)
                try await api.request("api/status")
                do {
                    _ = try await HostAPI(link.origin).load("")
                    preconditionFailure("Cookie must not cross sessions")
                } catch let error as ViewerError { precondition(error.code == "session_required") }
            }
            let direct = try Endpoint(DirectNetwork.baseURL(ip: ip, port: port), code: "ab2-d34")
            _ = try await HostAPI(direct.origin).load(direct.token)
            let pastedIntoPassword = try Endpoint(direct.origin.absoluteString,
                code: DirectNetwork.shareURL(ip: ip, port: port, token: token))
            _ = try await HostAPI(pastedIntoPassword.origin).load(pastedIntoPassword.token)
            do {
                _ = try await HostAPI(direct.origin).load("OLD123")
                preconditionFailure("A wrong passcode must fail")
            } catch let error as ViewerError { precondition(error.code == "passcode_rejected") }
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
        print("直连主机回环通过，含分享链接、二维码、旧链接、分组口令、会话隔离和错误口令拒绝")
    }

    /// 真正的 Mac 主机和控制端：输一次口令就记住，再连免口令，移除后要重新输。不采集画面，密钥只在内存里。
    /// 最后在真正的远程窗口里连着时移除，画面用合成图案，窗口不显示。
    @MainActor static func checkRemembering() async throws {
        let identity = try JSONSerialization.data(withJSONObject: ["privateKey": Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString(), "devices": []])
        let store = PairingStore(storage: .init(read: { (errSecSuccess, identity) }, add: { _ in errSecSuccess }, update: { _ in errSecSuccess }))
        await store.load()
        let settings = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), token = "AB2D34"
        let mac = HostController(displays: PlatformDisplays(settingsURL: settings), pairing: store)
        mac.directConfig = DirectNetworkConfig(enabled: true, port: 7444, token: token)
        mac.media = MediaEngine(backend: TailRTCBackend(useSystemAudioCapture: false)) // 不看系统剪贴板
        let server = HostHTTPServer(webRoot: settings, port: 0, handler: { req in
            if req.path == "/api/offer" { return try await syntheticOffer(req, mac) }
            let response = await mac.handle(req)
            guard req.path == "/api/status", response.status == 200, var json = try JSONSerialization.jsonObject(with: response.body) as? [String: Any] else { return response }
            json["screenRecording"] = true // 测试程序没有录屏权限，构建机也可能没有显示器
            json["displays"] = [["id": "test", "name": "Synthetic", "pixelWidth": 640, "pixelHeight": 360]]
            return try .json(json)
        }, createUpload: { _, _, _, _, _, _ in throw PlatformError("Unused", status: 500) }, downloadLookup: { _ in nil },
           // 与 App.swift 里的接法相同
           pairingVerifier: { [host = mac] headers, method, path, bodyHash in
               guard let deviceID = headers["x-tailremote-device-id"],
                     let timestamp = headers["x-tailremote-device-timestamp"],
                     let nonce = headers["x-tailremote-device-nonce"],
                     let signature = headers["x-tailremote-device-signature"] else { return .invalid }
               return await MainActor.run {
                   guard host.pairing.ready else { return .unavailable }
                   guard host.pairing.device(id: deviceID) != nil else { return .revoked }
                   return host.pairing.verifyDigest(deviceID: deviceID, timestamp: timestamp, nonce: nonce,
                                                   method: method, path: path, bodyHash: bodyHash, signature: signature,
                                                   consumeNonce: true) ? .valid : .invalid
               }
           })
        defer { Task { await server.stop() } }
        let origin = URL(string: DirectNetwork.baseURL(ip: "127.0.0.1", port: try await server.startLoopbackDirectForTesting(token: token)))!
        let first = HostAPI(origin)
        defer { first.forgetPairing() }
        _ = try await first.load("AB2-D34")
        let refusal = await first.remember(passcode: "AB2-D34", deviceName: "测试 Mac")
        precondition(refusal == nil && first.isTrusted && mac.pairedDevices.map(\.name) == ["测试 Mac"], "输过口令后没有记住")
        let second = HostAPI(origin)
        _ = try await second.load("")
        precondition(second.isTrusted, "记住后仍要口令")
        // 图片剪贴板走真主机和设备签名，两端都用私有剪贴板。
        let here = NSPasteboard(name: .init("cc-remote-test-\(UUID().uuidString)")), there = NSPasteboard(name: .init("cc-remote-test-\(UUID().uuidString)"))
        defer { here.releaseGlobally(); there.releaseGlobally() }
        mac.transfer.pasteboard = there
        let clips = ClipboardSync(api: second, pasteboard: here)
        for size in [16, 1600] { // 后一张约 7.7 MB，接近上限
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 3,
                                       hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: size * 3, bitsPerPixel: 24)!
            arc4random_buf(rep.bitmapData!, size * size * 3)
            let png = rep.representation(using: .png, properties: [:])!
            here.clearContents(); here.setData(png, forType: .png)
            let sent = await clips.settle(pasting: true)?.value
            precondition(sent == nil && there.data(forType: .png) == png, "图片没有传到主机")
            there.clearContents(); there.setData(rep.tiffRepresentation!, forType: .tiff)
            clips.pull(); await clips.waitForSync()
            let got = here.data(forType: .png)
            precondition(got != nil && got != png && NSBitmapImageRep(data: got!)?.pixelsWide == size, "没有取回主机的图片")
        }
        there.clearContents(); there.setString("纯文字", forType: .string)
        clips.pull(); await clips.waitForSync()
        precondition(here.string(forType: .string) == "纯文字")
        clips.stop()
        print("图片剪贴板经真主机和设备签名往返通过，含接近上限的大图")
        precondition(mac.revokePairing(deviceID: mac.pairedDevices[0].id))
        do {
            _ = try await HostAPI(origin).load("")
            preconditionFailure("移除后仍能免口令登录")
        } catch let error as ViewerError { precondition(error.code == "pairing_revoked", error.message) }
        let third = HostAPI(origin)
        _ = try await third.load(token)
        _ = await third.remember(passcode: token, deviceName: "测试 Mac")
        precondition(third.isTrusted && mac.pairedDevices.count == 1, "移除后重新输口令没有记住")
        print("Mac 主机和控制端：输一次口令就记住、再连免口令、移除后重新输口令，全部通过")

        HostBook.useScratch()
        let window = SessionWindow(), owner = Viewer()
        window.setupWindow(owner: owner)
        defer { window.window.close() }
        @MainActor func wait(_ what: String, _ seconds: Double, _ done: () -> Bool) async throws -> Double {
            let start = Date()
            while !done() {
                precondition(Date().timeIntervalSince(start) < seconds, "\(what)：没有等到。\(window.stageForTesting.titleText) \(window.stageForTesting.detailText)")
                try await Task.sleep(for: .milliseconds(5))
            }
            return Date().timeIntervalSince(start)
        }
        window.prefill(origin.absoluteString + "/t/" + token)
        // 主机会通知时靠通道里的消息；旧主机不通知，靠下一次请求被拒。
        for told in [true, false] {
            _ = try await wait("连上出画面", 20) { window.readyForTesting }
            precondition(mac.pairedDevices.count == 1 && mac.media.sessionCount == 1)
            let id = mac.pairedDevices[0].id
            if told { precondition(mac.revokePairing(deviceID: id)) } else {
                precondition(store.revoke(id: id))
                await window.requestForTesting()
            }
            let took = try await wait("移除后断开", 2) { !window.readyForTesting }
            let stage = window.stageForTesting
            precondition(stage.detailText == ViewerError.revoked.message && !stage.code.isHidden, "没有提示输口令：\(stage.titleText) \(stage.detailText)")
            try await Task.sleep(for: .seconds(2))
            precondition(!window.readyForTesting && !window.reconnecting && mac.pairedDevices.isEmpty, "被移除后又自动连回来了")
            print(String(format: "连着时移除（主机%@通知）：%.0f 毫秒后断开并提示输口令，没有自动重连", told ? "会" : "不会", took * 1000))
            mac.media.closeSessions(pairingDeviceID: id)
            stage.code.stringValue = token
            stage.pressForTesting("连接")
        }
        _ = try await wait("重新输口令后恢复", 20) { window.readyForTesting }
        precondition(mac.pairedDevices.count == 1)
        window.disconnect()
        HostAPI(origin).forgetPairing()
        print("移除后重新输口令，画面恢复")
    }

    /// 代替主机的 api/offer：照常协商和签名，但送合成画面，不采集屏幕。
    @MainActor static func syntheticOffer(_ req: HostRequest, _ mac: HostController) async throws -> HostResponse {
        let body = try JSONSerialization.jsonObject(with: req.body) as! [String: Any], sdp = body["sdp"] as! String
        let codec = body["preferredCodec"] as! String, id = UUID().uuidString
        let sender = try TailRTCBackend(useSystemAudioCapture: false).makeSession()
        let answer = try await sender.negotiateOffer(MediaTransportOfferOptions(sdp: sdp, fps: 30, codec: codec, preferredCodec: codec,
                                                                                hostIPs: ["127.0.0.1"], direct: true), onNegotiated: nil)
        mac.media.adoptForTesting(sender, sessionID: id, pairingDeviceID: req.headers["x-tailremote-device-id"])
        Task { @MainActor in
            let generator = SyntheticVideoGenerator(width: 640, height: 360)
            var n = 0
            while mac.media.sessionAccess(sessionID: id, callerIP: "127.0.0.1", direct: true) == .allowed {
                let now = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 1_000_000_000, method: .default).value
                if let frame = generator.nextTaggedFrame() { sender.pushVideoFrame(frame.pixelBuffer, timestampNs: now, forceKeyFrame: n % 15 == 0) }
                n += 1
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
        func hash(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }
        let message = "cc-offer-answer-v1\n\(id)\n\(hash(sdp))\n\(hash(answer.sdp))\n\(req.headers["x-tailremote-device-nonce"] ?? "")"
        return try .json(["sessionID": id, "sdp": answer.sdp],
                         extraHeaders: ["X-TailRemote-Host-Signature": mac.pairing.signHostIdentity(Data(message.utf8)) ?? ""])
    }

    @MainActor static func checkDirectForm() async throws {
        // Stop at the screen permission check after a successful login. Never negotiate a stream.
        NSApplication.shared.setActivationPolicy(.prohibited)
        let owner = Viewer()
        let emptyRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let server = HostHTTPServer(webRoot: emptyRoot, port: 0, handler: { req in
            precondition(req.direct && !req.local && req.clientIP == "127.0.0.1")
            return try .json(["platform": "macos", "displays": [] as [[String: Any]], "screenRecording": false])
        }, createUpload: { _, _, _, _, _, _ in throw PlatformError("Unused", status: 500) },
           downloadLookup: { _ in nil })
        do {
            let token = "AB2D34", ip = "127.0.0.1"
            let port = try await server.startLoopbackDirectForTesting(token: token)
            let base = DirectNetwork.baseURL(ip: ip, port: port)
            let link = DirectNetwork.shareURL(ip: ip, port: port, token: token)
            let qr = DirectNetwork.qrURL(ip: ip, port: port, token: token)
            owner.chooseNearby = { _ in base }

            @MainActor func submit(_ text: String, intoCode: Bool = false, address: String = "",
                                   oldCode: String = "", expecting: String = "屏幕录制") async {
                let session = SessionWindow()
                session.setupWindow(owner: owner)
                defer { session.window.close() }
                let fields = session.connectionFieldsForTesting
                fields.address.stringValue = address
                fields.code.stringValue = oldCode
                let field = intoCode ? fields.code : fields.address
                field.selectText(nil)
                guard let editor = field.currentEditor() as? NSTextView else { preconditionFailure("安全输入框不可编辑") }
                editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                precondition(editor.string == text && !session.window.isVisible)
                if !oldCode.isEmpty { precondition(fields.code.stringValue.isEmpty) }
                precondition(!fields.preview.stringValue.contains(token) && !fields.preview.stringValue.contains("OLD123"))
                let status = await session.submitForTesting()
                precondition(status.contains(expecting) && !session.window.isVisible)
            }

            for raw in [link, qr, base + "/?token=" + token] { await submit(raw, oldCode: "OLD123") }
            await submit(link, intoCode: true, address: base)
            await submit(link, intoCode: true)
            await submit("AB2-D34")
            await submit("OLD123", intoCode: true, address: base, expecting: "口令不对")
            await submit(link, intoCode: true, address: "127.0.0.1:1", expecting: "已选主机")
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
        print("离屏安全输入框到直连主机的 8 个连接场景通过")
    }

    @MainActor static func checkDisplayNotes() async throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: config) }
        let screens = PlatformDisplays(settingsURL: config)
        let id: CGDirectDisplayID = 0x7A11_0001
        func mode(_ width: Int, _ height: Int, scale: Int = 2, hz: Double = 60) -> PlatformDisplayMode {
            PlatformDisplayMode(width: width, height: height, pixelWidth: width * scale,
                                pixelHeight: height * scale, refreshRate: hz)
        }
        var current = mode(1440, 900)
        screens.virtualDisplayIDProvider = { id }
        screens.displayModeProvider = { requested in
            precondition(requested == id)
            return current
        }
        screens.applyVirtualHook = { width, height, retina in
            current = mode(width, height, scale: retina ? 2 : 1)
        }
        func decodeRow(omitting keys: [String] = []) throws -> Display {
            var row = screens.row(id, name: "Test")!
            for key in keys { row.removeValue(forKey: key) }
            return try JSONDecoder().decode(Display.self, from: JSONSerialization.data(withJSONObject: row))
        }

        try await screens.setVirtual(width: 1440, height: 900, hiDPI: true)
        let normal = try decodeRow()
        precondition(normal.degradedNote == nil && normal.requestedRefreshRate == 60)
        current = mode(1440, 900, scale: 1)
        let scaled = try decodeRow()
        let old = try decodeRow(omitting: ["requestedScale", "requestedPixelWidth", "requestedPixelHeight", "requestedRefreshRate"])
        precondition(scaled.degradedNote == "  ⚠ 当前 1×，目标 2×")
        precondition(old.degradedNote == "  ⚠ 显示模式与配置不符")
        current = mode(1440, 900, hz: 30)
        let drift = try decodeRow()
        let noTargetHz = try decodeRow(omitting: ["requestedRefreshRate"])
        precondition(drift.degradedNote == "  ⚠ 当前 30 Hz，目标 60 Hz")
        precondition(noTargetHz.degradedNote == "  ⚠ 显示模式与配置不符")
        for rate in [0.0, 59.94, 60.0] {
            current = mode(1440, 900, hz: rate)
            let ok = try decodeRow()
            precondition(ok.modeStatus == "ok" && ok.degradedNote == nil)
        }
        try await screens.match(id, width: 1180, height: 820, hiDPI: true)
        let matched = try decodeRow()
        let earlierHost = try decodeRow(omitting: ["matchesAppliedMode", "requestedRefreshRate"])
        precondition(matched.modeStatus == "degraded" && matched.requestedPixelWidth == 2880)
        precondition(matched.degradedNote == "  ⚠ 窗口适配模式与保存设置不同")
        precondition(earlierHost.degradedNote == "  ⚠ 目标分辨率 2880×1800")
        current = mode(1180, 820, scale: 1)
        let lostScale = try decodeRow()
        precondition(lostScale.matchesAppliedMode != true && lostScale.degradedNote == "  ⚠ 当前 1×，目标 2×")
        current = mode(1180, 820)
        await screens.restoreMatchedModes()
        let restored = try decodeRow()
        precondition(restored.matchesAppliedMode != true && restored.modeStatus == "ok" && restored.degradedNote == nil)
        print("虚拟屏缩放、分辨率、刷新率、窗口适配和旧主机提示通过")
    }

    @MainActor static func checkInputSources() {
        typealias Source = RemoteInputSource.Source
        let english = Source(id: "abc", languages: ["en"], ascii: true)
        let pinyin = Source(id: "pinyin", languages: ["zh-Hans"], ascii: false)
        let traditional = Source(id: "traditional", languages: ["zh_TW"], ascii: false)
        let enabled = [traditional, english, pinyin]
        func target(_ current: Source, _ previous: String? = nil) -> String? {
            RemoteInputSource.target(from: current, enabled: enabled, lastChinese: previous, preferredLatin: english.id)
        }
        precondition(target(pinyin) == english.id && target(traditional) == english.id)
        precondition(target(english, pinyin.id) == pinyin.id)
        precondition(target(english, "removed") == traditional.id)
        precondition(RemoteInputSource.target(from: english, enabled: [english],
                                              lastChinese: nil, preferredLatin: nil) == nil)
        let hex = Source(id: "hex", languages: ["", "en", "zh-Hans"], ascii: true)
        precondition(!hex.chinese && RemoteInputSource.target(from: english, enabled: [hex, english, pinyin],
                                                              lastChinese: nil, preferredLatin: nil) == pinyin.id)
        precondition(RemoteInputSource.canToggle(among: enabled) && !RemoteInputSource.canToggle(among: [english, hex])
            && !RemoteInputSource.canToggle(among: [pinyin]))
        print("中英输入法选择通过，含多个中文方案、已移除方案和单一键盘")
    }

    @MainActor static func checkInputOrdering() async {
        final class Log: @unchecked Sendable {
            private let lock = NSLock()
            private var events = [String]()
            func add(_ s: String) { lock.withLock { events.append(s) } }
            var all: [String] { lock.withLock { events } }
        }
        let input = SessionInputQueue(), order = Log(), releases = Log()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            input.enqueue(release: { releases.add("1") }) { order.add("a") }
            input.enqueueOnMain(release: { releases.add("2") }) { order.add("switch") }
            input.enqueue(release: { releases.add("3") }) { order.add("b") }
            input.enqueueOnMain(release: { releases.add("4") }) { order.add("switch") }
            input.enqueue(release: { releases.add("5"); done.resume() }) { order.add("c") }
        }
        input.close { order.add("up") }
        precondition(order.all == ["a", "switch", "b", "switch", "c", "up"])
        precondition(releases.all == ["1", "2", "3", "4", "5"])

        let closing = SessionInputQueue(), teardown = Log()
        closing.enqueueOnMain(release: { teardown.add("main") }) { preconditionFailure("关闭后不应切换输入法") }
        closing.enqueue(release: { teardown.add("letter") }) { preconditionFailure("关闭后不应派发字母") }
        closing.close { teardown.add("up") }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        precondition(teardown.all.sorted() == ["letter", "main", "up"])
        print("输入法切换与按键按序投递，关闭时取消未发送的切换和字母并归还预算")
    }

    @MainActor static func checkLiveStats() async {
        let first = HostStats(["sampleSeconds": 10, "framesCaptured": 150, "framesEncoded": 200, "totalEncodeTime": 6])
        let sample: [String: Any] = ["sampleSeconds": 12, "framesCaptured": 184, "framesEncoded": 238, "totalEncodeTime": 7.71]
        let next = HostStats(sample, previous: first)
        precondition(first.captureFPS == nil && next.captureFPS == 17 && next.encodedFPS == 19)
        precondition(abs((next.encodeMs ?? 0) - 45) < 0.001)
        var idle = sample
        idle["sampleSeconds"] = 13
        let stopped = HostStats(idle, previous: next)
        precondition(stopped.captureFPS == 0 && stopped.encodedFPS == 0 && stopped.encodeMs == nil)
        idle["framesCaptured"] = 1
        precondition(HostStats(idle, previous: next).captureFPS == nil)
        precondition(HostStats(sample, previous: stopped).encodedFPS == nil)
        let entries: [String: LinkStats.Entry] = ["v": ("inbound-rtp", ["kind": "video", "jitter": 0.0125])]
        let link = LinkStats(entries, at: 1, previous: nil)
        precondition(link.jitterMs == 12.5 && LinkStats(entries, at: 2, previous: link).lossPercent == nil)

        let host = StatsPoll(), network = StatsPoll()
        var writes = [Int]()
        var resume: CheckedContinuation<Int, Never>?
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            host.sample({ await withCheckedContinuation { resume = $0; entered.resume() } }) { writes.append($0) }
        }
        let slow = host.pending
        for _ in 0..<5 { host.sample({ 99 }) { writes.append($0) } }
        network.sample({ 1 }) { writes.append($0) }
        await network.pending?.value
        precondition(writes == [1], "慢请求不能阻塞链路采样，也不能并发堆积")
        host.cancel()
        host.sample({ 2 }) { writes.append($0) }
        await host.pending?.value
        resume?.resume(returning: 0)
        await slow?.value
        precondition(writes == [1, 2], "已取消的迟到结果不能覆盖新统计")
    }

    /// 图片剪贴板：只用私有剪贴板和合成图片。
    @MainActor static func clipboardImages(_ pb: NSPasteboard) async throws {
        func picture(_ width: Int, noise: Bool = false) -> NSBitmapImageRep {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: width, bitsPerSample: 8, samplesPerPixel: 3,
                                       hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 3, bitsPerPixel: 24)!
            if noise { arc4random_buf(rep.bitmapData!, width * width * 3) } else { memset(rep.bitmapData!, 90, width * width * 3) }
            return rep
        }
        let png = picture(20).representation(using: .png, properties: [:])!, other = picture(30).representation(using: .png, properties: [:])!
        precondition(ClipboardImage.encode(png) == png)
        precondition(ClipboardImage.encode(picture(20).tiffRepresentation!)?.starts(with: [0x89, 0x50]) == true, "TIFF 应转成 PNG")
        let big = ClipboardImage.encode(picture(2000, noise: true).tiffRepresentation!)
        precondition(big?.starts(with: [0xFF, 0xD8]) == true && big!.count <= ClipboardImage.maxBytes, "太大的图应改用 JPEG")
        precondition(ClipboardImage.encode(Data("不是图片".utf8)) == nil)

        var remote = (change: 1, text: "", image: Data?.none), calls = [String](), fail = false
        func make(_ images: Bool) -> ClipboardSync {
            ClipboardSync(pasteboard: pb, images: images) { path, body in
                if fail { throw URLError(.timedOut) }
                if let body {
                    calls.append(body["image"] == nil ? "写文字" : "写图片")
                    remote = (remote.change + 1, body["text"] as? String ?? "", (body["image"] as? String).flatMap { Data(base64Encoded: $0) })
                    return try JSONSerialization.data(withJSONObject: ["change": remote.change])
                }
                if path == "api/clipboard?image=1" {
                    calls.append("读图片")
                    return try JSONSerialization.data(withJSONObject: ["image": remote.image!.base64EncodedString(), "change": remote.change])
                }
                return try JSONSerialization.data(withJSONObject: ["text": remote.text, "change": remote.change, "image": remote.image != nil])
            }
        }
        func copy(_ data: Data) { pb.clearContents(); pb.setData(data, forType: .png) }
        let sync = make(true)
        copy(png); sync.push(); sync.pull(); await sync.waitForSync()
        precondition(calls == ["写图片"] && remote.image == png, "自己刚传过去的图不用再取回来")
        remote = (9, "", other); sync.push(); sync.pull(); await sync.waitForSync()
        precondition(calls == ["写图片", "读图片"] && pb.data(forType: .png) == other, "远端复制的图片没有取回")
        sync.push(); sync.pull(); await sync.waitForSync()
        precondition(calls.count == 2, "同一张图不能来回传")

        // 画面里复制新内容再粘贴；传不过去要说没传到，下次重试。
        calls = []; copy(png)
        let first = await sync.settle(pasting: true)?.value
        precondition(first == nil && remote.image == png && sync.settle(pasting: true) == nil)
        fail = true; copy(other)
        let failed = await sync.settle(pasting: true)?.value
        fail = false
        let retried = await sync.settle(pasting: true)?.value
        precondition(failed?.contains("重新粘贴") == true && retried == nil && remote.image == other)
        // 在远端按了复制：本机较早的内容不再覆盖它，移出时取回远端的。
        copy(png); precondition(sync.settle(pasting: false) == nil && sync.settle(pasting: true) == nil)
        remote = (20, "远端新复制", nil); sync.pull(); await sync.waitForSync()
        precondition(pb.string(forType: .string) == "远端新复制")

        // 临时内容和密码始终不传。
        calls = []
        func mark(_ text: String, _ type: String) { pb.clearContents(); pb.setString(text, forType: .string); pb.setString("", forType: .init(type)) }
        remote = (25, "主机上的旧内容", nil)
        mark("语音文字", "org.nspasteboard.TransientType"); sync.push(); sync.pull(); await sync.waitForSync()
        precondition(calls.isEmpty && pb.string(forType: .string) == "语音文字", "只是路过画面，旧内容不能盖掉本机刚复制的")
        let transient = await sync.settle(pasting: true)?.value
        precondition(transient?.contains("临时") == true, "临时内容没传，不能贴出主机的旧内容")
        mark("密码", "org.nspasteboard.ConcealedType")
        let secret = await sync.settle(pasting: true)?.value
        pb.clearContents(); pb.setData(png, forType: .png); pb.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        let hidden = await sync.settle(pasting: true)?.value
        precondition(secret?.contains("敏感") == true && hidden?.contains("敏感") == true && calls.isEmpty)
        remote.change = 26
        let menu = await sync.settle(pasting: true)?.value
        precondition(menu == nil && calls.isEmpty, "在远端用菜单复制了新内容，应当能粘贴")
        remote.change = 25
        sync.pull(); await sync.waitForSync()
        precondition(pb.data(forType: .png) == png)
        remote = (26, "主机新复制", nil); sync.pull(); await sync.waitForSync()
        precondition(pb.string(forType: .string) == "主机新复制", "主机有新复制时仍要取回")
        // 访达里复制的是文件，不当图片；打不开的图说明没传到。
        pb.clearContents(); pb.setString("file:///tmp/a.png", forType: .fileURL); pb.setData(png, forType: .png)
        let file = await sync.settle(pasting: true)?.value
        precondition(file == nil && ClipboardImage.source(pb) == nil)
        copy(Data("坏图片".utf8))
        let broken = await sync.settle(pasting: true)?.value
        precondition(broken?.contains("打不开") == true && calls.isEmpty)
        // 传不了的那一份：再粘贴仍提示，不挡住取回远端内容。
        let again = await sync.settle(pasting: true)?.value
        precondition(again?.contains("打不开") == true && calls.isEmpty)
        sync.pull(); await sync.waitForSync()
        precondition(pb.data(forType: .png) == Data("坏图片".utf8), "传不了的内容也不能被旧内容盖掉")
        remote = (30, "传不了也能取回", nil); sync.push(); sync.pull(); await sync.waitForSync()
        precondition(calls.isEmpty && pb.string(forType: .string) == "传不了也能取回")
        pb.clearContents(); pb.setString(String(repeating: "a", count: ClipboardSync.maxBytes + 1), forType: .string)
        let long = await sync.settle(pasting: true)?.value
        precondition(long?.contains("太大") == true && calls.isEmpty, "太长的文字不能贴出远端旧内容")
        precondition(sync.settle(pasting: false) == nil && sync.settle(pasting: true) == nil, "在远端复制后可以正常粘贴")
        sync.stop()

        calls = []; copy(png)
        let old = make(false)
        old.push(); await old.waitForSync()
        precondition(calls.isEmpty && old.settle(pasting: true) == nil, "旧主机不收图片，不能发过去")
        old.stop()
        print("图片剪贴板双向、粘贴等待、失败重试、敏感标记、坏图片和旧主机通过")
    }

    @MainActor static func main() async throws {
        try await checkDirectLinks()
        try await checkRemembering()
        try await checkDirectForm()
        checkInputSources()
        await checkInputOrdering()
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
        precondition(Receiver.event(#"{"type":"cursor-shape","cursor":"text"}"#, "cursor-shape", "cursor") == "text"
            && Receiver.event("video-ready", "cursor-shape", "cursor") == nil
            && Receiver.event(#"{"type":"other","cursor":"text"}"#, "cursor-shape", "cursor") == nil
            && Receiver.event(WindowFollow.message(displayKey: "abc"), "window-display", "id") == "abc", "主机消息解析错误")
        precondition(Desktop.cursor("text") == .iBeam && Desktop.cursor("ew-resize") == .resizeLeftRight && Desktop.cursor("unknown") == .arrow, "光标映射错误")
        let pb = NSPasteboard(name: NSPasteboard.Name("cc-remote-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents(); pb.setString("hello", forType: .string)
        precondition(ClipboardSync.shareableText(pb) == "hello", "剪贴板文本读取错误")
        pb.clearContents(); pb.setString("secret", forType: .string); pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        precondition(ClipboardSync.shareableText(pb) == nil, "敏感剪贴板内容不应同步")
        let syncTest = ClipboardSync(api: HostAPI(URL(string: "http://127.0.0.1:9")!), pasteboard: pb)
        let otherWindow = ClipboardSync(api: HostAPI(URL(string: "http://127.0.0.1:9")!), pasteboard: pb)
        let start = pb.changeCount
        syncTest.pull()
        otherWindow.push()
        syncTest.accept("stale", ifUnchanged: start)
        precondition(pb.string(forType: .string) == "secret", "切窗后旧会话仍能写回")
        syncTest.pull()
        pb.clearContents(); pb.setString("local-new", forType: .string)
        syncTest.accept("stale", ifUnchanged: start)
        precondition(pb.string(forType: .string) == "local-new", "迟到的拉取不应覆盖本机新内容")
        syncTest.pull()
        otherWindow.push(enabled: false)
        syncTest.accept("stale", ifUnchanged: pb.changeCount)
        precondition(pb.string(forType: .string) == "local-new", "未启用同步的窗口接管时也要取消旧拉取")
        syncTest.pull()
        syncTest.accept("from-remote", ifUnchanged: pb.changeCount)
        syncTest.stop()
        precondition(pb.string(forType: .string) == "from-remote", "远端剪贴板未写入本机")
        // 只使用私有剪贴板，等待任务本身完成而不依赖机器的调度时间。
        func copy(_ text: String) { pb.clearContents(); pb.setString(text, forType: .string) }
        var remote = "old", failUpload = true, calls = [String]()
        var duringUpload: (() -> Void)?
        let sync = ClipboardSync(pasteboard: pb) { path, body in
            precondition(path == "api/clipboard")
            if let text = body?["text"] as? String {
                calls.append("w:" + text)
                if failUpload { throw URLError(.timedOut) }
                let action = duringUpload
                duringUpload = nil
                action?()
                remote = text
            } else { calls.append("r:" + remote) }
            return try JSONSerialization.data(withJSONObject: ["text": remote])
        }
        copy("new"); sync.push(); sync.pull(); await sync.waitForSync()
        precondition(calls == ["w:new"] && pb.string(forType: .string) == "new", "上传失败后不能拉回旧内容")
        failUpload = false; sync.push(); await sync.waitForSync()
        precondition(remote == "new" && calls.count == 2, "接管时应重试失败的上传")
        remote = "two"; copy("new"); sync.push(); await sync.waitForSync()
        sync.push(); await sync.waitForSync()
        precondition(remote == "new" && calls.count == 3, "重复制需重新上传，未变化则去重")
        calls = []; copy("slow"); sync.push(); sync.pull(); await sync.waitForSync()
        precondition(calls == ["w:slow", "r:slow"], "拉取要等待上传完成")
        calls = []; duringUpload = { copy("b"); sync.push(); copy("c"); sync.push() }
        copy("a"); sync.push(); await sync.waitForSync()
        precondition(calls == ["w:a", "w:c"], "上传过程中只保留最新一份待传文本")
        calls = []; duringUpload = { copy("q") }
        copy("p"); sync.push(); await sync.waitForSync(); remote = "other"; sync.pull(); await sync.waitForSync()
        precondition(calls == ["w:p"] && pb.string(forType: .string) == "q", "尚未上传的复制内容不能被覆盖")
        sync.push(); await sync.waitForSync(); precondition(remote == "q")
        calls = []; copy("gone"); sync.push(); sync.stop(); sync.pull(); sync.stop()
        pb.clearContents(); pb.setString("pw", forType: .string); pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        sync.push(); await sync.waitForSync()
        precondition(calls.isEmpty, "停止后的待传内容和敏感内容不能上传")
        sync.stop()
        try await clipboardImages(pb)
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
        await checkLiveStats()
        let hostStats = HostStats(["captureFPS": 119.6, "encodedFPS": 118, "networkPath": "relay:hkg"])
        precondition(hostStats.captureFPS == 120 && hostStats.encodedFPS == 118 && hostStats.tailscale == "Tailscale DERP 中继（hkg）")
        precondition(HostStats(["fps": 60, "networkPath": "direct"]).tailscale == "Tailscale 直连" && HostStats([:]).captureFPS == nil)
        precondition(display.degradedNote == nil)
        try await checkDisplayNotes()
        let first = LinkStats(statsEntries(1_000_000, 900, 0), at: 10, previous: nil)
        precondition(first.path == "局域网直连" && first.rttMs == 12 && first.mbps == nil && first.lossPercent == nil)
        let second = LinkStats(statsEntries(3_500_000, 1890, 10), at: 12, previous: first)
        precondition(second.mbps == 10 && second.lossPercent == 1, "码率或丢包计算错误")
        precondition(LinkStats(statsEntries(10, 1, 0), at: 13, previous: second).mbps == nil, "重连后计数回退应显示未知")
        func fitHost(_ screens: [[String: Any]], modern: Bool = true) throws -> Host {
            var data: [String: Any] = ["platform": "macos", "displays": screens]
            if modern { data["supportsTemporaryDisplay"] = true }
            return try JSONDecoder().decode(Host.self, from: JSONSerialization.data(withJSONObject: data))
        }
        let real: [String: Any] = ["id": "real", "name": "主屏", "pixelWidth": 1920, "pixelHeight": 1080]
        var extra = real
        extra["id"] = "virtual"; extra["isVirtual"] = true; extra["primary"] = true
        let emptyHost = try fitHost([]), oldHost = try fitHost([real], modern: false)
        let savedHost = try fitHost([extra, real]), newHost = try fitHost([real])
        precondition(emptyHost.defaultDisplayIndex == nil && oldHost.fit == .legacy)
        precondition(savedHost.defaultDisplayIndex == 1 && savedHost.fit == .saved)
        precondition(newHost.defaultDisplayIndex == 0 && newHost.fit == .temporary)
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
        let pDefault = try BenchmarkProfile.resolve(env: ["CC_BENCHMARK": "1"])
        precondition(pDefault.enabled && pDefault.profile.width == 1280 && pDefault.profile.height == 720 && pDefault.profile.fps == 60)
        let p1080 = try BenchmarkProfile.resolve(env: ["CC_BENCHMARK": "1", "CC_BENCHMARK_PRESET": "1080p60"])
        precondition(p1080.profile.width == 1920 && p1080.profile.height == 1080 && p1080.profile.fps == 60)
        let p1440 = try BenchmarkProfile.resolve(env: ["CC_BENCHMARK": "1", "CC_BENCHMARK_PRESET": "1440p60"])
        precondition(p1440.profile.width == 2560 && p1440.profile.height == 1440 && p1440.profile.fps == 60)
        let p4k = try BenchmarkProfile.resolve(env: ["CC_BENCHMARK": "1", "CC_BENCHMARK_PRESET": "4k60", "CC_BENCHMARK_FRAMES": "90"])
        precondition(p4k.profile.width == 3840 && p4k.profile.height == 2160 && p4k.profile.targetFrames == 90 && p4k.profile.maxPushFrames >= 180)
        let retina = try BenchmarkProfile.resolve(env: ["CC_BENCHMARK": "1", "CC_BENCHMARK_PRESET": "3600x2338p30"])
        precondition(retina.profile.width == 3600 && retina.profile.height == 2338 && retina.profile.fps == 30)
        precondition((try? BenchmarkProfile.resolve(env: ["CC_BENCHMARK": "1", "CC_BENCHMARK_PRESET": "8k60"])) == nil)
        let backend = TailRTCBackend(useSystemAudioCapture: false)
        let env = ProcessInfo.processInfo.environment
        let native = env["CC_NATIVE_H264"] == "1"
        let (benchmark, profile) = try BenchmarkProfile.resolve(env: env)
        // 保留每 30 帧强制关键帧的旧基线；对照组只强制首帧，仍响应真实的关键帧请求。
        let periodicKeyframes = !benchmark || env["CC_BENCHMARK_NATURAL_KEYFRAMES"] != "1"
        let targetFrames = profile.targetFrames
        let maxPushFrames = profile.maxPushFrames
        for codec in (native ? ["H264"] : ["H265", "H264"]) {
            let start = DispatchTime.now().uptimeNanoseconds
            var arrivals = [UInt64]()
            if benchmark { arrivals.reserveCapacity(targetFrames + 64) }
            let sender = try backend.makeSession()
            let receiver = Receiver()
            defer { receiver.close(); sender.close() }
            let input = RemoteInput()
            input.macOSHost = true
            input.inputFeatures = ["wheel-phase", "rotate", "smart-zoom", "input-source"]
            input.send = { receiver.send($0, hover: $1) }
            var frames = 0, sent = false, cursor = ""
            var actualSize = (width: 0, height: 0)
            let collector = Messages()
            // 和正式会话一样串行接收输入；逐条转给独立的 MainActor 任务会打乱按键顺序。
            let inputQueue = SessionInputQueue()
            sender.onInputDataChannelMessage = { data, release in
                if data == RemoteInputSource.request {
                    inputQueue.enqueueOnMain(release: release) { collector.add(data) }
                } else {
                    inputQueue.enqueue(release: release) { collector.add(data) }
                }
            }
            defer {
                sender.onInputDataChannelMessage = nil
                inputQueue.close {}
            }
            sender.onDataChannelMessage = { data in
                precondition(data != RemoteInputSource.request, "输入法切换不能绕开有序输入队列")
                collector.add(data)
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
            let options = MediaTransportOfferOptions(sdp: offer, fps: profile.fps, codec: codec, preferredCodec: codec, hostIPs: ["127.0.0.1"], direct: true)
            if !benchmark && codec == "H265" {
                let capture = MediaCapture(transport: sender)
                precondition(capture.metrics().captureFPS == 0)
                capture.recordCapturedFrame(timestampNs: 0)
                capture.recordCapturedFrame(timestampNs: 50_000_000)
                precondition(capture.metrics().captureFPS == 0)
                capture.recordCapturedFrame(timestampNs: 100_000_000)
                precondition(capture.metrics().captureFPS == 20 && capture.metrics().framesCaptured == 3, "零时间戳的首帧也应计入采集帧率")
                // 独立协商，不让限速测试影响后面的送帧和画质测量。
                for fixed in [nil, 6_000_000] as [Int?] {
                    let probe = try backend.makeSession()
                    defer { probe.close() }
                    var config = options
                    config.direct = false
                    config.fixedBenchmarkBitrateBps = fixed
                    _ = try await probe.negotiateOffer(config, onNegotiated: nil)
                    probe.statsLock.withLock { stats in
                        stats.framesEncoded = 3
                        stats.firstFrameUptimeNs = 1_000_000_000
                        stats.lastFrameUptimeNs = 1_100_000_000
                        stats.totalEncodeNs = 9_000_000
                    }
                    let stats = await probe.stats(includeExtended: true)
                    precondition(stats["framesPerSecond"] as? Double == capture.metrics().captureFPS)
                    precondition(stats["avgEncodeMs"] as? Double == 3)
                    let basic = await probe.stats(includeExtended: false)
                    for key in ["receiverReportCount", "slabDrops", "nackCount", "retransmittedPacketsSent"] {
                        precondition(stats[key] != nil && basic[key] == nil)
                    }
                    precondition(probe.updateStream(maxBitrateMbps: 3, updateBitrate: true, fps: nil))
                    precondition(probe.stateLock.withLock { $0.targetBitrateBps } == (fixed ?? 3_000_000))
                    precondition(probe.updateStream(maxBitrateMbps: nil, updateBitrate: true, fps: nil))
                    precondition(probe.stateLock.withLock { $0.maxBitrateCapBps } == 25_000_000)
                }
            }
            let answer = try await sender.negotiateOffer(options, onNegotiated: nil)
            if !benchmark {
                precondition(sender.stateLock.withLock { $0.maxBitrateCapBps } == 40_000_000)
                let limits: [(Int?, Int)] = [(0, 1), (80, 50), (3, 3), (nil, 40)]
                for (requested, expected) in limits {
                    precondition(sender.updateStream(maxBitrateMbps: requested, updateBitrate: true, fps: nil))
                    precondition(sender.updateStream(maxBitrateMbps: nil, updateBitrate: false, fps: profile.fps))
                    precondition(sender.stateLock.withLock { $0.maxBitrateCapBps } == expected * 1_000_000)
                }
            }
            guard answer.sdp.contains(" \(codec)/90000") else { throw ViewerError("协商失败 \(codec)") }
            let (captureWidth, captureHeight) = MediaCapture.fittedPixelSize(
                width: profile.width, height: profile.height, fps: profile.fps, limits: answer.captureLimits)
            precondition(captureWidth >= 512 && captureHeight >= 16, "协商尺寸过小 \(captureWidth)×\(captureHeight)")
            let expectedRes = "\(captureWidth)×\(captureHeight)"
            if benchmark && (captureWidth != profile.width || captureHeight != profile.height) {
                print("警告：\(codec) 协商降至 \(expectedRes)，不能作为 \(profile.name) 原尺寸结果")
            }
            let trace = benchmark ? Receiver.CadenceTrace(capacity: targetFrames + 64) : nil
            let sampler = benchmark ? BenchmarkSampler(width: captureWidth, psnrStride: profile.psnrStride) : nil
            receiver.display(on: view, trace: trace) { image in
                let w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image)
                precondition(w == captureWidth && h == captureHeight, "解码分辨率 \(w)×\(h) 与协商尺寸 \(expectedRes) 不一致")
                actualSize = (w, h)
                if let sampler {
                    let now = DispatchTime.now().uptimeNanoseconds
                    arrivals.append(now)
                    sampler.enqueueDecoded(image, arrivedAt: now)
                }
                frames += 1
            }
            try await receiver.apply(answer.sdp)
            let coldFrames = 30
            let control = ProducerControl()
            let senderBox = UncheckedBox(sender)
            let producerQueue = DispatchQueue(label: "cc.loopback.producer", qos: .userInitiated)
            let intervalNs = UInt64(1_000_000_000 / max(1, profile.fps))
            producerQueue.async {
                let generator = SyntheticVideoGenerator(width: captureWidth, height: captureHeight)
                var pushTimestamps = [UInt64]()
                var genDurationsNs = [UInt64]()
                var pushDurationsNs = [UInt64]()
                if benchmark {
                    pushTimestamps.reserveCapacity(maxPushFrames)
                    genDurationsNs.reserveCapacity(maxPushFrames)
                    pushDurationsNs.reserveCapacity(maxPushFrames)
                }
                var pushed = 0
                var slowWorkTotal = 0, slowWorkSteady = 0
                var slowPushTotal = 0, slowPushSteady = 0
                var timerLateTotal = 0, timerLateSteady = 0
                var nextFrame = DispatchTime.now().uptimeNanoseconds
                var scheduledAt = nextFrame
                for n in 0..<maxPushFrames {
                    if control.isStopped { break }
                    let iterStart = DispatchTime.now().uptimeNanoseconds
                    if benchmark, pushed > 0, iterStart > scheduledAt + intervalNs / 4 {
                        timerLateTotal += 1
                        if pushed >= coldFrames { timerLateSteady += 1 }
                    }
                    if let frame = generator.nextTaggedFrame(highEntropy: benchmark) {
                        let ts = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 1_000_000_000, method: .default).value
                        sampler?.recordPushed(frameID: frame.frameID, pixelBuffer: frame.pixelBuffer)
                        let beforePush = DispatchTime.now().uptimeNanoseconds
                        let forceKeyframe = periodicKeyframes ? n % 30 == 0 : pushed == 0
                        senderBox.value.pushVideoFrame(frame.pixelBuffer, timestampNs: ts, forceKeyFrame: forceKeyframe)
                        let afterPush = DispatchTime.now().uptimeNanoseconds
                        if benchmark {
                            let isSteady = pushed >= coldFrames
                            let genNs = beforePush >= iterStart ? beforePush - iterStart : 0
                            let pushNs = afterPush >= beforePush ? afterPush - beforePush : 0
                            let workNs = afterPush >= iterStart ? afterPush - iterStart : 0
                            pushTimestamps.append(beforePush)
                            genDurationsNs.append(genNs)
                            pushDurationsNs.append(pushNs)
                            if workNs > intervalNs {
                                slowWorkTotal += 1
                                if isSteady { slowWorkSteady += 1 }
                            }
                            if pushNs > intervalNs {
                                slowPushTotal += 1
                                if isSteady { slowPushSteady += 1 }
                            }
                        }
                        pushed += 1
                    }
                    // 固定目标帧率输入；在独立后台队列造帧与抽样，避免占用主线程。
                    if benchmark {
                        let now = DispatchTime.now().uptimeNanoseconds
                        nextFrame = max(now, nextFrame + intervalNs)
                        scheduledAt = nextFrame
                        if nextFrame > now, control.waitNextFrame(nanoseconds: nextFrame - now) { break }
                    } else if control.waitNextFrame(nanoseconds: intervalNs) { break }
                }
                control.markDone(ProducerMetrics(
                    pushed: pushed,
                    pushTimestamps: pushTimestamps,
                    genDurationsNs: genDurationsNs,
                    pushDurationsNs: pushDurationsNs,
                    slowWorkTotal: slowWorkTotal,
                    slowWorkSteady: slowWorkSteady,
                    slowPushTotal: slowPushTotal,
                    slowPushSteady: slowPushSteady,
                    timerLateTotal: timerLateTotal,
                    timerLateSteady: timerLateSteady
                ))
            }
            let loopStart = DispatchTime.now().uptimeNanoseconds
            let maxWaitNs: UInt64 = benchmark ? max(15_000_000_000, UInt64(maxPushFrames) * intervalNs + 5_000_000_000) : 12_000_000_000
            var drainDeadline: UInt64?
            var steadyStartStats: (atNs: UInt64, stats: [String: Any])?
            while true {
                if receiver.ready && !sent {
                    input.key(55, down: true, mods: 8)
                    input.key(8, down: true, mods: 8)
                    input.pointer(CGPoint(x: 0.5, y: 1), mods: 0, button: 2, down: true)
                    input.scroll(dx: 2, dy: -3, pixels: true, mods: 0)
                    input.release()
                    input.release()
                    input.perform(.missionControl)
                    input.perform(.showDesktop)
                    input.perform(.inputSource)
                    _ = sender.sendDataChannelText(#"{"type":"cursor-shape","cursor":"text"}"#)
                    sent = true
                }
                if benchmark, steadyStartStats == nil, frames >= coldFrames {
                    let snap = await sender.stats(includeExtended: true)
                    steadyStartStats = (DispatchTime.now().uptimeNanoseconds, snap)
                }
                if frames >= targetFrames && collector.valid && collector.sourceSwitches == 1 && cursor == "text" { break }
                let now = DispatchTime.now().uptimeNanoseconds
                if now - loopStart >= maxWaitNs { break }
                if control.isDone {
                    if drainDeadline == nil { drainDeadline = now + 250_000_000 }
                    if now >= drainDeadline! { break }
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            control.requestStop()
            let producerMetrics = await control.waitUntilDone()
            let pushed = producerMetrics.pushed
            var senderEndStats: (atNs: UInt64, stats: [String: Any])?
            if benchmark {
                let snap = await sender.stats(includeExtended: true)
                senderEndStats = (DispatchTime.now().uptimeNanoseconds, snap)
            }
            #if DECODER_PROBE
            let decoded = ReceiverVideoDecoderFactory.nativeH264Frames
            print("自研 H.264 路径解码 \(decoded) 帧")
            precondition(native ? decoded >= 30 : decoded == 0)
            #endif
            precondition(view.resolution == expectedRes, "视图分辨率 \(view.resolution) 与协商尺寸 \(expectedRes) 不一致")
            let actualRes = actualSize.width > 0 ? "\(actualSize.width)×\(actualSize.height)" : view.resolution
            let sample = await receiver.linkStats(previous: nil)
            let later = await receiver.linkStats(previous: sample)
            print("\(codec) 媒体路径 \(later?.path ?? "无")，RTT \(later?.rttMs.map(String.init) ?? "无") ms")
            precondition(later?.path == "本机回环" && later?.mbps != nil, "回环链路统计不可用")
            #if CC_TAILRTC_VIEWER
            precondition(later?.jitterMs?.isFinite == true, "视频到达抖动不可用")
            #endif
            receiver.stopRendering()
            let sampleStats = sampler?.finish()
            view.stop()
            print("\(codec) 档位=\(profile.name) 请求=\(profile.width)×\(profile.height) 协商=\(expectedRes) 实测=\(actualRes)，收到 \(frames) 帧，输入及释放校验 \(collector.valid)")
            if benchmark, let first = arrivals.first, let sampleStats {
                let totalDecoded = receiver.takeFrameCount()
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
                func durP95Ms(_ durationsNs: ArraySlice<UInt64>) -> Double? {
                    guard !durationsNs.isEmpty else { return nil }
                    return percentile(durationsNs.map { Double($0) / 1e6 }.sorted(), 0.95)
                }
                func steadyFps(_ stamps: ArraySlice<UInt64>) -> Double? {
                    guard stamps.count >= 2, let head = stamps.first, let tail = stamps.last, tail > head else { return nil }
                    return Double(stamps.count - 1) / (Double(tail - head) / 1e9)
                }
                func fmt1(_ value: Double?) -> String {
                    value.map { String(format: "%.1f", $0) } ?? "无"
                }
                func fmt2(_ value: Double?) -> String {
                    value.map { String(format: "%.2f", $0) } ?? "无"
                }
                func statInt(_ dict: [String: Any], _ key: String) -> Int? {
                    (dict[key] as? NSNumber)?.intValue
                }
                func statDouble(_ dict: [String: Any], _ key: String) -> Double? {
                    (dict[key] as? NSNumber)?.doubleValue
                }
                print("送入编码 \(pushed) 帧，解码入口 \(decodeStamps.count) 帧，后台入队 \(enqueueStamps.count) 帧，渲染忙丢弃 \(busyDrops) 帧，采样失败 \(sampleFails) 帧，主线程合并 \(coalesced) 帧，主线程回调 \(arrivals.count) 帧，采样背压跳过 \(sampleStats.skipped) 帧（离屏视图无物理显示扫描，以上入队/回调均不代表物理上屏）")
                precondition(sampleStats.latencies.count >= targetFrames / 2, "有效帧编号样本不足")
                precondition(sampleStats.sampleCount > 0)
                let psnr = 10 * log10(255.0 * 255.0 * Double(sampleStats.sampleCount) / max(1, sampleStats.squaredError))
                let allLat = sampleStats.latencies.sorted()
                let coldLat = sampleStats.latencies.prefix(coldFrames).sorted()
                let steadyLat = sampleStats.latencies.dropFirst(coldFrames).sorted()
                let offerMs = String(format: "%.1f", Double(offerDone - start) / 1e6)
                let firstMs = String(format: "%.1f", Double(first - start) / 1e6)
                let psnrStr = String(format: "%.2f", psnr)
                print("回环测量 \(codec) \(profile.name) 实际=\(actualRes) offer=\(offerMs) 首帧=\(firstMs) 稳定期fps(前\(coldFrames)后) 解码/入队/回调=\(fmt1(steadyFps(decodeStamps.dropFirst(coldFrames))))/\(fmt1(steadyFps(enqueueStamps.dropFirst(coldFrames))))/\(fmt1(steadyFps(arrivals.dropFirst(coldFrames)))) 主线程回调时延 p50/p95/p99 全量=\(fmt1(percentile(allLat, 0.50)))/\(fmt1(percentile(allLat, 0.95)))/\(fmt1(percentile(allLat, 0.99))) 前\(coldFrames)=\(fmt1(percentile(coldLat, 0.50)))/\(fmt1(percentile(coldLat, 0.95)))/\(fmt1(percentile(coldLat, 0.99))) 稳态=\(fmt1(percentile(steadyLat, 0.50)))/\(fmt1(percentile(steadyLat, 0.95)))/\(fmt1(percentile(steadyLat, 0.99))) ms Y-PSNR=\(psnrStr) dB(PSNR帧=\(sampleStats.psnrFrames)) 样本=\(sampleStats.latencies.count)")
                print("分阶段间隔 p95(全量/前\(coldFrames)/稳态) \(codec) \(profile.name) 解码入口=\(fmt1(gapP95(decodeStamps[...])))/\(fmt1(gapP95(decodeStamps.prefix(coldFrames))))/\(fmt1(gapP95(decodeStamps.dropFirst(coldFrames)))) ms 后台入队=\(fmt1(gapP95(enqueueStamps[...])))/\(fmt1(gapP95(enqueueStamps.prefix(coldFrames))))/\(fmt1(gapP95(enqueueStamps.dropFirst(coldFrames)))) ms 主线程回调=\(fmt1(gapP95(arrivals[...])))/\(fmt1(gapP95(arrivals.prefix(coldFrames))))/\(fmt1(gapP95(arrivals.dropFirst(coldFrames)))) ms")
                let pushStamps = producerMetrics.pushTimestamps
                #if CC_TAILRTC_VIEWER
                if let transport = receiver.transport {
                    let gate = transport.videoProbe
                    let stats = transport.stats()
                    let early = arrivals.prefix(coldFrames)
                    let gap = zip(early, early.dropFirst()).map { Double($1 - $0) / 1e6 }.max()
                    func elapsed(_ stamp: UInt64?) -> String {
                        fmt1(stamp.map { Double($0 - start) / 1e6 })
                    }
                    print("原生启动 \(codec) \(profile.name) 首包组帧=\(elapsed(gate.firstArrival)) 首帧解码=\(elapsed(decodeStamps.first)) 首次拒收=\(elapsed(gate.firstDrop)) 前30帧最大间隔=\(fmt1(gap)) ms 在途峰值=\(gate.peak) 入口丢弃=\(gate.dropped) 完整帧=\(stats.frames_received) 等关键帧丢弃=\(stats.frames_dropped) PLI=\(stats.plis_sent)")
                }
                #endif
                let genDurs = producerMetrics.genDurationsNs
                let pushDurs = producerMetrics.pushDurationsNs
                print("发送生产诊断(全量/前\(coldFrames)后稳态) \(codec) \(profile.name) 实际送帧fps=\(fmt1(steadyFps(pushStamps[...])))/\(fmt1(steadyFps(pushStamps.dropFirst(coldFrames)))) 造帧含采样p95=\(fmt2(durP95Ms(genDurs[...])))/\(fmt2(durP95Ms(genDurs.dropFirst(coldFrames)))) ms pushVideoFrame p95=\(fmt2(durP95Ms(pushDurs[...])))/\(fmt2(durP95Ms(pushDurs.dropFirst(coldFrames)))) ms 过慢帧(帧处理>周期/push>周期/起跑晚>1/4周期)=\(producerMetrics.slowWorkTotal)/\(producerMetrics.slowPushTotal)/\(producerMetrics.timerLateTotal) 稳态=\(producerMetrics.slowWorkSteady)/\(producerMetrics.slowPushSteady)/\(producerMetrics.timerLateSteady)")
                if let endSnap = senderEndStats {
                    let endDict = endSnap.stats
                    let totalEncoded = statInt(endDict, "framesEncoded") ?? 0
                    let totalFramesSent = statInt(endDict, "framesSent") ?? 0
                    let totalBytesSent = statInt(endDict, "bytesSent") ?? 0
                    let totalEncodeSec = statDouble(endDict, "totalEncodeTime") ?? 0
                    let totalAvgEncodeMs = statDouble(endDict, "avgEncodeMs")
                    let endTargetMbps = statDouble(endDict, "targetBitrate").map { $0 / 1_000_000.0 }
                    func counts(_ key: String) -> String {
                        guard let total = statInt(endDict, key) else { return "无/无" }
                        guard let start = steadyStartStats, let before = statInt(start.stats, key), total >= before else { return "\(total)/无" }
                        return "\(total)/\(total - before)"
                    }
                    print("关键帧对照 \(codec) \(profile.name) 强制策略=\(periodicKeyframes ? "每30帧" : "仅首帧")（仍响应关键帧请求）总量/第\(coldFrames)次回调采样后 发送关键帧=\(counts("keyFramesEncoded")) PLI=\(counts("pliCount")) 发送队列丢弃包=\(counts("slabDrops"))")
                    let pliCount = statInt(endDict, "pliCount") ?? 0
                    let nackCount = statInt(endDict, "nackCount") ?? 0
                    let rtxPackets = statInt(endDict, "retransmittedPacketsSent") ?? 0
                    let totalSentMbps: Double? = pushStamps.first.flatMap { firstPush in
                        guard endSnap.atNs > firstPush else { return nil }
                        let sec = Double(endSnap.atNs - firstPush) / 1e9
                        return sec > 0.01 ? Double(totalBytesSent) * 8.0 / sec / 1_000_000.0 : nil
                    }
                    var steadyEncodedStr = "无"
                    var steadyAvgEncodeMs: Double?
                    var steadySentMbps: Double?
                    var startTargetMbps: Double?
                    if let startSnap = steadyStartStats, endSnap.atNs > startSnap.atNs {
                        let startDict = startSnap.stats
                        let startEncoded = statInt(startDict, "framesEncoded") ?? 0
                        let startBytes = statInt(startDict, "bytesSent") ?? 0
                        let startEncodeSec = statDouble(startDict, "totalEncodeTime") ?? 0
                        startTargetMbps = statDouble(startDict, "targetBitrate").map { $0 / 1_000_000.0 }
                        let deltaEncoded = max(0, totalEncoded - startEncoded)
                        steadyEncodedStr = "\(deltaEncoded)"
                        if deltaEncoded > 0 {
                            steadyAvgEncodeMs = max(0, totalEncodeSec - startEncodeSec) * 1000.0 / Double(deltaEncoded)
                        }
                        let steadySec = Double(endSnap.atNs - startSnap.atNs) / 1e9
                        if steadySec > 0.01 {
                            steadySentMbps = Double(max(0, totalBytesSent - startBytes)) * 8.0 / steadySec / 1_000_000.0
                        }
                    }
                    print("发送编码网络统计 \(codec) \(profile.name) [总量:首推至结束 | 稳态:第\(coldFrames)回调至结束] 编码帧数=\(totalEncoded)(稳态=\(steadyEncodedStr)) 发送帧数=\(totalFramesSent) avgEncodeMs=\(fmt2(totalAvgEncodeMs))(稳态=\(fmt2(steadyAvgEncodeMs))) 实际发送Mbps=\(fmt2(totalSentMbps))(稳态=\(fmt2(steadySentMbps))) 目标码率Mbps=\(fmt2(endTargetMbps))(稳态起=\(fmt2(startTargetMbps))) PLI=\(pliCount) NACK=\(nackCount) 重传包=\(rtxPackets)")
                }
            }
            guard frames >= targetFrames, collector.valid, cursor == "text" else {
                throw ViewerError("回环检查未通过：\(codec) 收帧 \(frames)/\(targetFrames)，输入 \(collector.valid)，光标 \(cursor == "text")")
            }
            precondition(collector.sourceSwitches == 1, "输入法切换必须且只能到达主机一次")
            if !benchmark {
                collector.checkChannelOrdering()
                print("中英切换指令经实际数据通道到达一次，无系统输入注入")
                // 麦克风的声音走同一个连接，但不进键鼠队列，也不占它的预算。
                let mic = MicFrames(), inputs = collector.received
                sender.onMicPacket = { raw in if let frame = MicPacket.parse(raw) { mic.add(frame) } }
                for i in 0..<50 {
                    receiver.sendMic(MicPacket.encode(.init(sequence: UInt16(i), first: i == 0, payload: Data(repeating: UInt8(i), count: 80)))!)
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                receiver.sendMic(MicPacket.encode(.init(sequence: 50, end: true))!)
                try await Task.sleep(nanoseconds: 300_000_000)
                sender.onMicPacket = nil
                let got = mic.all
                precondition(got.count == 51 && got.contains { $0.first } && got.contains { $0.end } && Set(got.map(\.sequence)).count == 51, "麦克风只到了 \(got.count) 帧")
                precondition(collector.received == inputs, "麦克风的声音进了键鼠队列")
                precondition(sender.stateLock.withLock { $0.pendingInboundDCItems } == 0)
                print("麦克风 51 帧经实际数据通道到达，不进键鼠队列")
            }
        }
    }
}

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

private struct BenchmarkProfile {
    let name: String
    let width: Int
    let height: Int
    let fps: Int
    let targetFrames: Int
    let maxPushFrames: Int
    let psnrStride: Int

    static func resolve(env: [String: String]) throws -> (enabled: Bool, profile: BenchmarkProfile) {
        let rawBench = (env["CC_BENCHMARK"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawPreset = (env["CC_BENCHMARK_PRESET"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let enabled = !rawBench.isEmpty && rawBench != "0" && rawBench != "false"
        guard enabled else {
            return (false, BenchmarkProfile(name: "720p60", width: 1280, height: 720, fps: 60,
                                            targetFrames: 30, maxPushFrames: 360, psnrStride: 1))
        }
        let token = !rawPreset.isEmpty ? rawPreset : (["1", "true", "yes"].contains(rawBench) ? "720p60" : rawBench)
        let base: BenchmarkProfile
        switch token {
        case "720p", "720p60":
            base = BenchmarkProfile(name: "720p60", width: 1280, height: 720, fps: 60,
                                    targetFrames: 180, maxPushFrames: 360, psnrStride: 1)
        case "1080p", "1080p60":
            base = BenchmarkProfile(name: "1080p60", width: 1920, height: 1080, fps: 60,
                                    targetFrames: 180, maxPushFrames: 360, psnrStride: 2)
        case "1440p", "1440p60":
            base = BenchmarkProfile(name: "1440p60", width: 2560, height: 1440, fps: 60,
                                    targetFrames: 180, maxPushFrames: 360, psnrStride: 3)
        case "4k", "4k60", "2160p", "2160p60":
            base = BenchmarkProfile(name: "4K60", width: 3840, height: 2160, fps: 60,
                                    targetFrames: 150, maxPushFrames: 330, psnrStride: 4)
        case "3600x2338p30":
            base = BenchmarkProfile(name: "3600x2338p30", width: 3600, height: 2338, fps: 30,
                                    targetFrames: 150, maxPushFrames: 330, psnrStride: 4)
        default:
            throw ViewerError("不支持的基准档位 \(token)，可选 720p60、1080p60、1440p60、4K60、3600x2338p30")
        }
        if let rawFrames = env["CC_BENCHMARK_FRAMES"], let parsed = Int(rawFrames) {
            let clamped = min(max(parsed, 60), 600)
            return (true, BenchmarkProfile(name: base.name, width: base.width, height: base.height, fps: base.fps,
                                           targetFrames: clamped, maxPushFrames: max(clamped * 2, clamped + 180),
                                           psnrStride: base.psnrStride))
        }
        return (true, base)
    }
}

private struct ProducerMetrics: Sendable {
    let pushed: Int
    let pushTimestamps: [UInt64]
    let genDurationsNs: [UInt64]
    let pushDurationsNs: [UInt64]
    let slowWorkTotal: Int
    let slowWorkSteady: Int
    let slowPushTotal: Int
    let slowPushSteady: Int
    let timerLateTotal: Int
    let timerLateSteady: Int

    static let empty = ProducerMetrics(
        pushed: 0, pushTimestamps: [], genDurationsNs: [], pushDurationsNs: [],
        slowWorkTotal: 0, slowWorkSteady: 0, slowPushTotal: 0, slowPushSteady: 0,
        timerLateTotal: 0, timerLateSteady: 0
    )
}

private final class ProducerControl: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var done = false
    private var metrics = ProducerMetrics.empty
    private var onDone: ((ProducerMetrics) -> Void)?
    private let stopSem = DispatchSemaphore(value: 0)

    var isStopped: Bool { lock.withLock { stopped } }
    var isDone: Bool { lock.withLock { done } }

    func requestStop() {
        let shouldSignal = lock.withLock { () -> Bool in
            if stopped { return false }
            stopped = true
            return true
        }
        if shouldSignal { stopSem.signal() }
    }

    func waitNextFrame(nanoseconds: UInt64) -> Bool {
        stopSem.wait(timeout: .now() + .nanoseconds(Int(min(nanoseconds, UInt64(Int.max))))) == .success
    }

    func markDone(_ result: ProducerMetrics) {
        let callback = lock.withLock { () -> ((ProducerMetrics) -> Void)? in
            done = true
            metrics = result
            let cb = onDone
            onDone = nil
            return cb
        }
        callback?(result)
    }

    func waitUntilDone() async -> ProducerMetrics {
        await withCheckedContinuation { cont in
            let existing = lock.withLock { () -> ProducerMetrics? in
                if done { return metrics }
                onDone = { cont.resume(returning: $0) }
                return nil
            }
            if let existing { cont.resume(returning: existing) }
        }
    }
}

private final class BenchmarkSampler: @unchecked Sendable {
    private let queue = DispatchQueue(label: "cc.loopback.sampler", qos: .userInitiated)
    private let lock = NSLock()
    private var captures = [UInt16: (sentAt: UInt64, luma: [UInt8]?)]()
    private var latencies = [Double]()
    private var squaredError = 0.0
    private var sampleCount = 0
    private var psnrFrames = 0
    private var inFlight = 0
    private var skippedForBackpressure = 0
    private let step: Int
    private let psnrStride: Int
    private var pushCounter = 0

    init(width: Int, psnrStride: Int) {
        self.step = max(17, Int((Double(width) / 1280.0 * 17.0).rounded()) | 1)
        self.psnrStride = max(1, psnrStride)
    }

    func recordPushed(frameID: UInt16, pixelBuffer: CVPixelBuffer) {
        let wantPSNR = pushCounter % psnrStride == 0
        pushCounter += 1
        let luma = wantPSNR ? Self.sampleLuma(pixelBuffer, step: step) : nil
        let sentAt = DispatchTime.now().uptimeNanoseconds
        lock.withLock {
            captures[frameID] = (sentAt, luma)
        }
    }

    func enqueueDecoded(_ image: CVPixelBuffer, arrivedAt: UInt64) {
        let accepted = lock.withLock { () -> Bool in
            guard inFlight < 2 else {
                skippedForBackpressure += 1
                return false
            }
            inFlight += 1
            return true
        }
        guard accepted else { return }
        let step = self.step
        let bufferBox = UncheckedBox(image)
        queue.async { [weak self] in
            guard let self else { return }
            let img = bufferBox.value
            let id = SyntheticVideoGenerator.frameID(in: img)
            let entry: (sentAt: UInt64, luma: [UInt8]?)? = id.flatMap { key in
                self.lock.withLock { self.captures.removeValue(forKey: key) }
            }
            var sqErr = 0.0
            var count = 0
            if let source = entry?.luma {
                let decoded = Self.sampleLuma(img, step: step)
                if decoded.count == source.count {
                    for (a, b) in zip(source, decoded) {
                        let delta = Double(a) - Double(b)
                        sqErr += delta * delta
                    }
                    count = decoded.count
                }
            }
            self.lock.withLock {
                if let entry, arrivedAt >= entry.sentAt {
                    self.latencies.append(Double(arrivedAt - entry.sentAt) / 1e6)
                }
                if count > 0 {
                    self.squaredError += sqErr
                    self.sampleCount += count
                    self.psnrFrames += 1
                }
                self.inFlight -= 1
            }
        }
    }

    func finish() -> (latencies: [Double], squaredError: Double, sampleCount: Int, psnrFrames: Int, skipped: Int) {
        queue.sync {}
        return lock.withLock {
            (latencies, squaredError, sampleCount, psnrFrames, skippedForBackpressure)
        }
    }

    // 使用与分辨率成比例的非整块奇数步长采样亮度，避开顶端帧号区域，不持有编码器的缓冲区。
    private static func sampleLuma(_ image: CVPixelBuffer, step: Int) -> [UInt8] {
        precondition(CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self)
        let pitch = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let height = CVPixelBufferGetHeightOfPlane(image, 0)
        let width = CVPixelBufferGetWidthOfPlane(image, 0)
        let full = CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        var samples = [UInt8]()
        samples.reserveCapacity(((max(0, height - 16) + step - 1) / step) * ((width + step - 1) / step))
        for y in stride(from: 16, to: height, by: step) {
            let row = base + y * pitch
            for x in stride(from: 0, to: width, by: step) {
                let v = row[x]
                samples.append(full ? UInt8(16 + (Int(v) * 219 + 127) / 255) : v)
            }
        }
        return samples
    }
}

private final class MicFrames: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = [MicPacket.Frame]()
    var all: [MicPacket.Frame] { lock.withLock { frames } }
    func add(_ frame: MicPacket.Frame) { lock.withLock { frames.append(frame) } }
}

private final class Messages: @unchecked Sendable {
    private let lock = NSLock()
    private var events = [BinaryInputFrame]()
    private var ack = false
    private var switches = 0
    private var count = 0
    var sourceSwitches: Int { lock.withLock { switches } }
    var received: Int { lock.withLock { count } }
    func add(_ data: Data) {
        lock.withLock {
            count += 1
            if data == Data("video-ready".utf8) { ack = true }
            if data == Data("switch-input-source".utf8) { switches += 1 }
            if let event = BinaryInputFrame.decode(data) { events.append(event) }
        }
    }
    func checkChannelOrdering() {
        var sample = lock.withLock { events }
        guard let index = sample.firstIndex(where: { if case .wheelExtended = $0 { return true }; return false }) else {
            preconditionFailure("缺少滚轮事件")
        }
        let wheel = sample.remove(at: index)
        let replay = Messages()
        replay.ack = true
        for i in 0...sample.count {
            replay.events = sample
            replay.events.insert(wheel, at: i)
            precondition(replay.valid, "滚轮到达顺序不应影响桌面快捷键校验")
        }
        replay.events = sample
        precondition(!replay.valid)
        replay.events = sample + [wheel, wheel]
        precondition(!replay.valid)
        replay.events = sample + [wheel]
        replay.events.swapAt(sample.count - 2, sample.count - 1)
        precondition(!replay.valid)
        replay.events = sample.dropLast() + [wheel]
        precondition(!replay.valid)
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
            // 滚轮走无序通道，不能要求它先于可靠通道上的桌面快捷键抵达。
            let ordered = events.filter { if case .wheelExtended = $0 { return false }; return true }
            return ack && events.count == 7 + actions.count && ordered.count == 6 + actions.count &&
            ordered.suffix(actions.count).elementsEqual(actions) &&
            events.contains(.key(down: true, modifiers: 8, isRepeat: false, code: "KeyC")) &&
            events.contains(.key(down: false, modifiers: 0, isRepeat: false, code: "KeyC")) &&
            events.contains(.key(down: false, modifiers: 0, isRepeat: false, code: "MetaLeft")) &&
            events.contains(.mouseButton(down: false, modifiers: 0, button: 2, x: 32768, y: 65535, seq: 2)) &&
            events.contains(.wheelExtended(modifiers: 0, isPixel: true, hasCoords: true, continuous: false,
                                           phase: 0, momentum: 0, x: 32768, y: 65535, dx: -2, dy: 3))
        }
    }
}
