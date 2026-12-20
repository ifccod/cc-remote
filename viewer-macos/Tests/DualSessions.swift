import AppKit
import CoreMedia
import CoreVideo
import os
@testable import TailRemote

extension Loopback {
    // 两个离屏桌面使用不同画面、按键和光标。输入只在会话队列中解码，不派发系统事件。
    @MainActor static func checkDualSessions(_ backend: TailRTCBackend) async throws {
        for closeHEVC in [true, false] {
            let a = try TestDesktop(backend, codec: "H265", width: 1280, height: 720, key: 0, cursor: "text")
            defer { a.close() }
            let b = try TestDesktop(backend, codec: "H264", width: 960, height: 540, key: 1, cursor: "pointer")
            defer { b.close() }
            try await a.connect()
            try await b.connect()
            try await feed([a, b]) { a.peer.ready && b.peer.ready && min(a.frames, b.frames) >= 20 }
            let (first, other) = closeHEVC ? (a, b) : (b, a)
            for stream in [a, b] {
                let stats = await stream.peer.linkStats(previous: nil)
                precondition(stats?.path == "本机回环")
                stream.press()
            }
            first.release()
            try await feed([a, b]) { first.matches(4) && other.matches(2) }
            let stopped = first.frames
            first.close()
            let before = other.frames
            other.release()
            other.press()
            other.release()
            try await feed([other]) { other.frames >= before + 30 && other.matches(8) }
            precondition(other.peer.ready && first.frames == stopped && first.matches(4))
            print("双会话隔离通过：先关闭 \(first.codec)，另一桌面继续收帧，按键与鼠标独立释放")
        }
    }

    @MainActor private static func feed(_ streams: [TestDesktop], until done: () -> Bool) async throws {
        let deadline = DispatchTime.now() + .seconds(8)
        while !done() {
            guard DispatchTime.now() < deadline else { throw ViewerError("双会话收帧或输入校验超时") }
            for stream in streams {
                guard let frame = stream.generator.nextTaggedFrame() else { throw ViewerError("无法生成双会话测试帧") }
                let time = CMClockGetTime(CMClockGetHostTimeClock())
                let ns = CMTimeConvertScale(time, timescale: 1_000_000_000, method: .default).value
                stream.sender.pushVideoFrame(frame.pixelBuffer, timestampNs: ns, forceKeyFrame: frame.frameID % 30 == 0)
            }
            try await Task.sleep(nanoseconds: 33_333_333)
        }
    }
}

@MainActor private final class TestDesktop {
    let codec: String, key: UInt16, cursor: String
    let generator: SyntheticVideoGenerator
    let sender: TailRTCSession
    let peer = Receiver(), input = RemoteInput(), controls = SessionInputQueue()
    let view = Desktop(frame: CGRect(x: 0, y: 0, width: 960, height: 540))
    private let received = OSAllocatedUnfairLock(initialState: [Data]())
    private var expected = [Data](), shape = "", closed = false
    private(set) var frames = 0

    init(_ backend: TailRTCBackend, codec: String, width: Int, height: Int, key: UInt16, cursor: String) throws {
        self.codec = codec
        self.key = key
        self.cursor = cursor
        generator = SyntheticVideoGenerator(width: width, height: height)
        sender = try backend.makeSession()
        sender.onInputDataChannelMessage = { [controls, received] data, release in
            controls.enqueue(release: release) {
                precondition(BinaryInputFrame.decode(data) != nil)
                received.withLock { $0.append(data) }
            }
        }
        input.send = { [weak self] data, hover in
            guard let self else { return }
            precondition(!hover && !self.closed)
            self.expected.append(data)
            self.peer.send(data)
        }
        peer.onCursor = { [weak self] in self?.shape = $0 }
        peer.display(on: view) { [weak self] image in
            precondition(CVPixelBufferGetWidth(image) == width && CVPixelBufferGetHeight(image) == height)
            self?.frames += 1
        }
    }

    func connect() async throws {
        let raw = try await peer.offer(codec: codec, audio: false)
        let offer = raw.split(whereSeparator: \.isNewline).filter { line in
            guard line.hasPrefix("a=candidate:") else { return true }
            let fields = line.split(separator: " ")
            return fields.count >= 8 && fields[4] == "127.0.0.1" && fields[2].lowercased() == "udp"
        }.joined(separator: "\r\n") + "\r\n"
        precondition(offer.contains("a=candidate:"))
        let options = MediaTransportOfferOptions(sdp: offer, fps: 30, codec: codec, preferredCodec: codec,
                                                  hostIPs: ["127.0.0.1"], direct: true)
        let answer = try await sender.negotiateOffer(options, onNegotiated: nil)
        precondition(answer.sdp.contains(" \(codec)/90000"))
        try await peer.apply(answer.sdp)
    }

    func press() {
        precondition(sender.sendDataChannelText(#"{"type":"cursor-shape","cursor":"\#(cursor)"}"#))
        precondition(input.key(key, down: true, mods: 0))
        input.pointer(CGPoint(x: key == 0 ? 0.25 : 0.75, y: 0.5), mods: 0, button: 0, down: true)
    }

    func release() {
        input.release()
        input.release()
    }

    func matches(_ count: Int) -> Bool {
        shape == cursor && expected.count == count && received.withLock { $0 } == expected
    }

    func close() {
        guard !closed else { return }
        closed = true
        peer.close()
        view.stop()
        sender.onInputDataChannelMessage = nil
        controls.close {}
        sender.close()
    }
}
