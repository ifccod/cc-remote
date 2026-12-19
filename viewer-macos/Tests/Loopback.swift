import AppKit
import Foundation
import CoreMedia
import CoreVideo
@testable import TailRemote

// 只连接进程内的 TailRTC，使用合成画面，只解析输入，不向系统派发事件。
@main struct Loopback {
    @MainActor static func main() async throws {
        let link = try Endpoint("HTTP://127.0.0.1:7444/T/ABCDEF", code: "")
        precondition(link.origin.absoluteString == "http://127.0.0.1:7444" && link.token == "ABCDEF")
        let bare = try Endpoint("127.0.0.1", code: "123456")
        precondition(bare.origin == link.origin && bare.token == "123456")
        precondition((try? Endpoint("http://a:b@localhost/", code: "")) == nil)
        let display = Display(id: "1", name: "test", pixelWidth: 5120, pixelHeight: 2880, refreshRate: 60, isVirtual: false, primary: true)
        precondition(display.limit(1) == ["maxWidth": 2560, "maxHeight": 1440])
        precondition(display.limit(2) == ["maxWidth": 1920, "maxHeight": 1080])
        Viewer.checkLayout()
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
        print("离屏窗口布局、缩放、临时虚拟屏配置通过")
        let backend = TailRTCBackend(useSystemAudioCapture: false)
        for codec in ["H265", "H264"] {
            let sender = try backend.makeSession()
            let receiver = Receiver()
            defer { receiver.close(); sender.close() }
            let input = RemoteInput()
            input.send = { receiver.send($0, hover: $1) }
            var frames = 0, sent = false
            let collector = Messages()
            sender.onDataChannelMessage = { data in collector.add(data) }
            receiver.onFrame = { image in
                precondition(CVPixelBufferGetWidth(image) == 1280 && CVPixelBufferGetHeight(image) == 720)
                view.show(image)
                frames += 1
            }
            receiver.onFailure = { print($0) }
            let offer = try await receiver.offer(codec: codec, audio: false)
            let options = MediaTransportOfferOptions(sdp: offer, fps: 60, codec: codec, preferredCodec: codec, hostIPs: ["127.0.0.1"], direct: true)
            let answer = try await sender.negotiateOffer(options, onNegotiated: nil)
            guard answer.sdp.contains(" \(codec)/90000") else { throw ViewerError("协商失败 \(codec)") }
            try await receiver.apply(answer.sdp)
            let generator = SyntheticVideoGenerator(width: 1280, height: 720)
            for n in 0..<360 {
                if let frame = generator.nextTaggedFrame() {
                    let now = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 1_000_000_000, method: .default).value
                    sender.pushVideoFrame(frame.pixelBuffer, timestampNs: now, forceKeyFrame: n % 30 == 0)
                }
                if receiver.ready && !sent {
                    input.key(55, down: true, mods: 8)
                    input.key(8, down: true, mods: 8)
                    input.pointer(CGPoint(x: 0.5, y: 1), mods: 0, button: 2, down: true)
                    input.scroll(dx: 2, dy: -3, pixels: true, mods: 0)
                    input.release()
                    input.release()
                    sent = true
                }
                if frames >= 30 && collector.valid { break }
                try await Task.sleep(nanoseconds: 16_666_667)
            }
            precondition(view.resolution == "1280×720")
            view.stop()
            print("\(codec) 1280×720，收到 \(frames) 帧，输入及释放校验 \(collector.valid)")
            guard frames >= 30, collector.valid else { throw ViewerError("回环检查未通过") }
        }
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
            ack && events.count == 7 && events.contains(.key(down: true, modifiers: 8, isRepeat: false, code: "KeyC")) &&
            events.contains(.key(down: false, modifiers: 0, isRepeat: false, code: "KeyC")) &&
            events.contains(.key(down: false, modifiers: 0, isRepeat: false, code: "MetaLeft")) &&
            events.contains(.mouseButton(down: false, modifiers: 0, button: 2, x: 32768, y: 65535, seq: 2)) &&
            events.contains(.wheel(modifiers: 0, isPixel: true, hasCoords: true, x: 32768, y: 65535, dx: -2, dy: 3))
        }
    }
}
