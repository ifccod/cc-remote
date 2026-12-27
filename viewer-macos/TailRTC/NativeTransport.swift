import CCNativeRTC
import CoreVideo
import Foundation
import os

// The owner serializes offer/apply/input/stats on the viewer's main queue. Only
// the callback sink crosses into C. It never owns the transport or its pointer.
final class NativeTransport {
    private final class Peer: @unchecked Sendable {
        let client: OpaquePointer
        let sink: NativeSink

        init(receiver: Receiver, audio: Bool) throws {
            let sink = NativeSink(receiver: receiver, audio: audio)
            var config = sink.callbacks()
            guard let client = tailrtc_client_create(&config) else {
                throw ViewerError("无法初始化 TailRTC 接收端。")
            }
            self.sink = sink
            self.client = client
        }

        func finish() {
            // No queue or renderer lock is held across the I/O thread join.
            tailrtc_client_destroy(client)
            sink.finish()
        }
    }

    #if NATIVE_RECEIVER_TEST
    let finished = DispatchSemaphore(value: 0)
    var audioProbe: NativeAudio? { sink.audio }
    #endif
    #if LOOPBACK_TEST || NATIVE_RECEIVER_TEST
    var videoProbe: NativeSink.Gate { sink.snapshot }
    #endif
    private let peer: Peer
    fileprivate var inputOpen = false
    fileprivate var mouseOpen = false
    fileprivate var sink: NativeSink { peer.sink }

    init(receiver: Receiver, audio: Bool) throws {
        peer = try Peer(receiver: receiver, audio: audio)
    }

    deinit {
        peer.sink.stop()
        // A decoder can transiently hold the last Receiver reference. Always
        // drain on another queue, even when the UI forgot to call close().
        #if NATIVE_RECEIVER_TEST
        let done = finished
        #endif
        DispatchQueue.global(qos: .userInitiated).async { [peer] in
            peer.finish()
            #if NATIVE_RECEIVER_TEST
            done.signal()
            #endif
        }
    }

    func offer(codec: String, audio: Bool, local: UInt32?) throws -> String {
        guard codec == "H264" || codec == "H265" else { throw ViewerError("接收端不支持所选编码。") }
        let address = local.map { ip in
            [24, 16, 8, 0].map { String((ip >> $0) & 255) }.joined(separator: ".")
        }
        var buffer = [CChar](repeating: 0, count: 16_384)
        let size = buffer.count
        let length = tailrtc_client_create_offer(peer.client, codec, audio ? 1 : 0, address, &buffer, size)
        guard length > 0, length < size else { throw ViewerError("无法创建 TailRTC 媒体协商请求。") }
        return String(cString: buffer)
    }

    func apply(_ answer: String) throws {
        guard !answer.utf8.contains(0), tailrtc_client_apply_answer(peer.client, answer) == 0 else {
            throw ViewerError("TailRTC 无法接受主机的媒体协商应答。")
        }
    }

    func send(_ data: Data, hover: Bool, binary: Bool) -> Bool {
        let channel = hover && mouseOpen ? "mouse" : "input"
        return data.withUnsafeBytes { bytes in
            tailrtc_client_send(peer.client, channel, bytes.bindMemory(to: UInt8.self).baseAddress,
                                bytes.count, binary ? 1 : 0) == 0
        }
    }

    func sendDroppable(_ data: Data) {
        data.withUnsafeBytes { bytes in
            _ = tailrtc_client_send_droppable(peer.client, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
    }

    func requestKeyframe() { tailrtc_client_request_keyframe(peer.client) }

    func stats() -> tailrtc_client_stats_t {
        var values = tailrtc_client_stats_t()
        tailrtc_client_get_stats(peer.client, &values)
        return values
    }
}

extension Receiver {
    var inputOpen: Bool { transport?.inputOpen == true }

    @MainActor func offer(codec: String, audio: Bool, lanInterfaceIP: UInt32? = nil) async throws -> String {
        try Task.checkCancellation()
        guard !closed, transport == nil else { throw ViewerError("请新建接收会话。") }
        let session = try NativeTransport(receiver: self, audio: audio)
        let sdp = try session.offer(codec: codec, audio: audio, local: lanInterfaceIP)
        transport = session
        setMuted(muted)
        return sdp
    }

    @MainActor func applyFilteredAnswer(_ filtered: String) async throws {
        guard let transport else { throw ViewerError("尚未初始化接收端。") }
        try transport.apply(filtered)
    }

    func send(_ data: Data, hover: Bool = false, binary: Bool = true) {
        guard !closed, let transport, transport.inputOpen else { return }
        if !transport.send(data, hover: hover, binary: binary), !hover {
            DispatchQueue.main.async { [weak self] in self?.fail("输入通道中断。") }
        }
    }

    /// 麦克风的声音不保序，没打开或积压时直接丢，不能占键鼠的通道。
    func sendMic(_ data: Data) {
        guard !closed else { return }
        transport?.sendDroppable(data)
    }

    func setMuted(_ muted: Bool) { transport?.sink.audio?.setMuted(muted) }
    func closeTransport() { transport = nil }

    @MainActor func linkStats(previous: LinkStats?) async -> LinkStats? {
        guard !closed, let stats = transport?.stats(), stats.ice_connected != 0 else { return nil }
        let path: String
        switch stats.path {
        case TAILRTC_PATH_LOOPBACK: path = "本机回环"
        case TAILRTC_PATH_TAILNET: path = "Tailscale 隧道"
        case TAILRTC_PATH_LAN: path = "局域网直连"
        case TAILRTC_PATH_IPV4: path = "IPv4 直连"
        default: path = "未知"
        }
        return LinkStats(path: path, rttMs: stats.rtt_ms,
                         jitter: stats.video_jitter_valid != 0 ? stats.video_jitter_ms : nil,
                         videoBytes: stats.video_bytes_received,
                         packets: stats.video_packets_received, lost: stats.packets_lost,
                         at: ProcessInfo.processInfo.systemUptime, previous: previous)
    }
}

// All C buffers are borrowed under the client lock. Only copy bounded data and
// enqueue here. Neither the main queue nor a decoder is waited on from C.
final class NativeSink: @unchecked Sendable {
    private weak var receiver: Receiver?
    let audio: NativeAudio?
    private let video = DispatchQueue(label: "cc.tailrtc.video", qos: .userInitiated)
    private var decoder: NativeVideoDecoder?
    private var currentCodec: NativeVideoDecoder.Codec?
    private let gate = OSAllocatedUnfairLock(initialState: Gate())

    struct Gate {
        static let unitLimit = 8 * 1024 * 1024
        var stopped = false
        private(set) var videoCount = 0
        private(set) var videoBytes = 0
        private var lastArrival: UInt64?
        private var burstStart: UInt64?
        private var starting = true
        var dropped = 0
        var lostReference = false
        var pendingPLI = false
        var lastPLI: UInt64?
        var texts = 0
        #if LOOPBACK_TEST || NATIVE_RECEIVER_TEST
        var firstArrival: UInt64?
        var firstDrop: UInt64?
        var peak = 0
        #endif

        mutating func admitVideo(key: Bool, size: Int, now: UInt64) -> Bool {
            guard !stopped else { return false }
            // The first VideoToolbox session takes 80-130 ms to initialize on a
            // cold process, longer under load. Dropping a reference meanwhile
            // costs a whole new keyframe. Later, a repaired gap can release several references
            // together. Only rearm on an idle decoder, never on a backlog.
            if let lastArrival {
                if !starting && videoCount == 0 && now &- lastArrival >= 40_000_000 {
                    burstStart = now
                }
            } else {
                burstStart = now
            }
            lastArrival = now
            // At 60 fps the next live picture can arrive while the decoder
            // still holds four to six recovered references. Cover two frame
            // periods after the first repair, without delaying any decode.
            let window: UInt64 = starting ? 400_000_000 : 40_000_000
            let inBurst = burstStart.map { now &- $0 < window } ?? false
            let extraRoom = inBurst && videoCount < (starting ? 48 : 12) && size <= Self.unitLimit - videoBytes
            guard (1...Self.unitLimit).contains(size), videoCount < 4 || extraRoom,
                  key || !lostReference else {
                dropped += 1
                lostReference = true
                return false
            }
            videoCount += 1
            videoBytes += size
            lostReference = false
            return true
        }

        mutating func completeVideo(size: Int) {
            videoCount -= 1
            videoBytes -= size
            if starting && videoCount < 4 {
                starting = false
                burstStart = nil
            }
        }

        mutating func reservePLI(now: UInt64) -> Bool {
            guard !stopped, !pendingPLI, lastPLI.map({ now &- $0 >= 200_000_000 }) ?? true else { return false }
            pendingPLI = true
            lastPLI = now
            return true
        }
    }

    #if LOOPBACK_TEST || NATIVE_RECEIVER_TEST
    var snapshot: Gate { gate.withLock { $0 } }
    #endif

    init(receiver: Receiver, audio: Bool) {
        self.receiver = receiver
        self.audio = audio ? NativeAudio { [weak receiver] in
            DispatchQueue.main.async { [weak receiver] in
                receiver?.fail("无法播放主机声音，请检查输出设备或关闭声音后重连。")
            }
        } : nil
    }

    private static func get(_ context: UnsafeMutableRawPointer?) -> NativeSink {
        Unmanaged<NativeSink>.fromOpaque(context!).takeUnretainedValue()
    }

    func callbacks() -> tailrtc_client_config_t {
        var config = tailrtc_client_config_t()
        // Receiver.checkReady sends request-keyframe as soon as input opens.
        config.defer_initial_pli = 1
        config.user_data = Unmanaged.passUnretained(self).toOpaque()
        config.on_disconnected = { context in
            NativeSink.get(context).onMain { owner, session in
                session.inputOpen = false
                session.mouseOpen = false
                owner.fail("连接已断开，请重新连接。")
                owner.close()
            }
        }
        config.on_datachannel_open = { context, label in
            guard let label else { return }
            let name = String(cString: label)
            NativeSink.get(context).onMain { owner, session in
                if name == "input" {
                    session.inputOpen = true
                    owner.checkReady()
                } else if name == "mouse" {
                    session.mouseOpen = true
                }
            }
        }
        config.on_datachannel_message = { context, label, data, size, binary in
            guard binary == 0, let data, (1..<128).contains(size), let label, strcmp(label, "input") == 0 else { return }
            NativeSink.get(context).text(data, count: size)
        }
        config.on_video_frame = { context, codec, data, size, timestamp, key in
            NativeSink.get(context).frame(codec, data, size, timestamp, key != 0)
        }
        if audio != nil {
            config.on_audio_packet = { context, data, size, sequence, timestamp in
                guard let data else { return }
                NativeSink.get(context).audio?.push(data, count: size, sequence: sequence, timestamp: timestamp)
            }
        }
        return config
    }

    private func onMain(_ body: @escaping (Receiver, NativeTransport) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let owner = self.receiver, !owner.closed,
                  let session = owner.transport, session.sink === self else { return }
            body(owner, session)
        }
    }

    private func text(_ bytes: UnsafePointer<UInt8>, count: Int) {
        let admitted = gate.withLock { state in
            guard !state.stopped, state.texts < 16 else { return false }
            state.texts += 1
            return true
        }
        guard admitted else { return }
        let copy = Data(bytes: bytes, count: count)
        onMain { [weak self] owner, _ in
            self?.gate.withLock { $0.texts -= 1 }
            if let text = String(data: copy, encoding: .utf8) { owner.receiveText(text) }
        }
    }

    private func requestKeyframe() {
        let now = DispatchTime.now().uptimeNanoseconds
        guard gate.withLock({ $0.reservePLI(now: now) }) else { return }
        onMain { [weak self] _, session in
            session.requestKeyframe()
            self?.gate.withLock { $0.pendingPLI = false }
        }
    }

    private func frame(_ codec: tailrtc_video_codec_t, _ bytes: UnsafePointer<UInt8>?,
                       _ size: Int, _ timestamp: UInt32, _ key: Bool) {
        let valid = bytes != nil && (codec == TAILRTC_CODEC_H264 || codec == TAILRTC_CODEC_H265)
        let now = DispatchTime.now().uptimeNanoseconds
        let admission = gate.withLock { state -> (accepted: Bool, lost: Bool) in
            let lost = state.lostReference
            let accepted = state.admitVideo(key: key, size: valid ? size : 0, now: now)
            #if LOOPBACK_TEST || NATIVE_RECEIVER_TEST
            if state.firstArrival == nil { state.firstArrival = now }
            if !accepted && state.firstDrop == nil { state.firstDrop = now }
            state.peak = max(state.peak, state.videoCount)
            #endif
            return (accepted, lost)
        }
        guard admission.accepted, let bytes else { requestKeyframe(); return }
        let copy = Data(bytes: bytes, count: size)
        let format: NativeVideoDecoder.Codec = codec == TAILRTC_CODEC_H265 ? .h265 : .h264
        video.async { [self] in
            defer { gate.withLock { $0.completeVideo(size: size) } }
            guard !gate.withLock({ $0.stopped }) else { return }
            if format != currentCodec {
                decoder = NativeVideoDecoder(codec: format)
                currentCodec = format
            }
            guard let decoder else { return }
            do {
                if let image = try decoder.decode(copy, timestamp90k: timestamp, missingFrames: admission.lost) {
                    if !gate.withLock({ $0.stopped }) { receiver?.render(image) }
                } else if decoder.needsKeyFrame {
                    requestKeyframe()
                }
            } catch {
                requestKeyframe()
            }
        }
    }

    func stop() {
        gate.withLock { $0.stopped = true }
        audio?.stop()
    }

    func finish() {
        video.sync { decoder?.reset(); decoder = nil }
        audio?.finish()
    }
}
