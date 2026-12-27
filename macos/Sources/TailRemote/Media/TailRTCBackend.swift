import CoreMedia
import CTailRTC
import Foundation
import os
import OSLog
import ScreenCaptureKit
import VideoToolbox

final class TailRTCBackend {
    static let supportedCodecs: [String] = {
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) {
            return ["H265", "H264"]
        }
        return ["H264"]
    }()

    var supportedCodecs: [String] { Self.supportedCodecs }
    private let useSystemAudioCapture: Bool

    init(useSystemAudioCapture: Bool = true) {
        self.useSystemAudioCapture = useSystemAudioCapture
    }

    @MainActor
    func makeSession() throws -> TailRTCSession {
        try TailRTCSession(useSystemAudioCapture: useSystemAudioCapture)
    }
}

final class TailRTCCallbackBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var _session: TailRTCSession?

    init(session: TailRTCSession) {
        self._session = session
    }

    var session: TailRTCSession? {
        lock.withLock { _session }
    }

    func detach() {
        lock.withLock { _session = nil }
    }
}

final class TailRTCSession {
    let useSystemAudioCapture: Bool
    @MainActor var hasAudio: Bool = false

    @MainActor var onConnected: (() -> Void)?
    @MainActor var onDisconnected: (() -> Void)?
    @MainActor var onDataChannelOpen: ((String) -> Void)?
    @MainActor var onDataChannelMessage: ((Data) -> Void)?

    var onInputDataChannelMessage: ((Data, @escaping () -> Void) -> Void)? {
        get { stateLock.withLock { $0.onInputDataChannelMessage } }
        set { stateLock.withLock { $0.onInputDataChannelMessage = newValue } }
    }
    /// 控制端麦克风的声音。在网络线程上调用，指针只在调用期间有效。
    var onMicPacket: ((UnsafeRawBufferPointer) -> Void)? {
        get { stateLock.withLock { $0.onMicPacket } }
        set { stateLock.withLock { $0.onMicPacket = newValue } }
    }

    var onFrameDropped: (() -> Void)? {
        get { stateLock.withLock { $0.onFrameDropped } }
        set { stateLock.withLock { $0.onFrameDropped = newValue } }
    }

    var onKeyframeRequest: (() -> Void)? {
        get { stateLock.withLock { $0.onKeyframeRequest } }
        set { stateLock.withLock { $0.onKeyframeRequest = newValue } }
    }

    var rtc: OpaquePointer?
    private var callbackBox: TailRTCCallbackBox?
    private var callbackBoxPtr: Unmanaged<TailRTCCallbackBox>?

    @MainActor private var closed = false
    @MainActor private var negotiationComplete = false
    @MainActor private var pendingConnectedCallback = false
    @MainActor private var connected = false
    @MainActor private var negotiatedHostIPs: [String] = []
    @MainActor private var livenessTask: Task<Void, Never>?
    #if CC_TAILRTC_VIEWER
    @MainActor private var firstPictureRate = FirstPictureRate()
    #endif
    @MainActor var systemAudioOutput: TailRTCSystemAudioOutput?
    @MainActor var systemAudioCaptureTask: Task<SCStream, Error>?

    struct OwnedVTEncoder {
        let session: VTCompressionSession
        let callbackBox: TailRTCCallbackBox
        let callbackBoxRef: Unmanaged<TailRTCCallbackBox>
        let isLowLatencyRateControl: Bool

        func invalidateAndRelease() {
            callbackBox.detach()
            VTCompressionSessionInvalidate(session)
            callbackBoxRef.release()
        }
    }

    struct VideoStats {
        var width: Int = 0
        var height: Int = 0
        var framesEncoded: Int = 0
        var totalEncodeNs: UInt64 = 0
        var firstFrameUptimeNs: UInt64 = 0
        var lastFrameUptimeNs: UInt64 = 0
        var encoderDisplayName: String = "VideoToolbox Low Latency"
    }

    #if CC_TAILRTC_VIEWER
    enum LargeKeyframeCodec: Sendable { case h264, hevc }
    #endif

    struct SessionState: @unchecked Sendable {
        var onFrameDropped: (() -> Void)?
        var onKeyframeRequest: (() -> Void)?
        var onInputDataChannelMessage: ((Data, @escaping () -> Void) -> Void)?
        var onMicPacket: ((UnsafeRawBufferPointer) -> Void)?
        var lastKeyframeRequestCallbackNs: UInt64 = 0
        var pendingKeyFrame = false
        var keyFrameDropCount: Int = 0
        #if CC_TAILRTC_VIEWER
        var queuedKeyFrame = false
        var canSendMotion: Bool { queuedKeyFrame && !pendingKeyFrame && keyFrameDropCount == 0 }

        // Keep the UHD policy. At smaller sizes the serial capture queue
        // can still grow faster than VideoToolbox can drain it. Use its
        // existing latest-picture path only once measured lag is present.
        func shouldMergeMotion(pixels: Int, capturedNs: Int64, nowNs: Int64,
                               viewerHasPicture: Bool) -> Bool {
            guard canSendMotion else { return false }
            if pixels >= 3840 * 2160 { return true }
            guard pixels > 2560 * 1440, viewerHasPicture, largeAVCKeyframe,
                  directPath, fixedBenchmarkBitrateBps == nil,
                  capturedNs > 0, nowNs >= capturedNs else { return false }
            return nowNs - capturedNs >= 17_000_000
        }

        var largeKeyframe: LargeKeyframeCodec?
        var largeAVCKeyframe: Bool { largeKeyframe == .h264 }
        var waitingForVideoQueue = false
        var refreshStartUs: UInt64 = 0
        var retriedRefresh = false

        func refreshInFlight(nowUs: @autoclosure () -> UInt64) -> Bool {
            // A missing encoder callback must not block capture indefinitely.
            refreshStartUs != 0 && (nowUs() &- refreshStartUs) < 250_000
        }

        mutating func completeRefresh(startUs: UInt64) {
            if refreshStartUs == startUs { refreshStartUs = 0 }
        }

        // Count packets, including parameter sets, rather than estimating
        // size from the display dimensions. HEVC can have a large first
        // burst even at 1080p. Keep the marker until the next complete key.
        @discardableResult
        mutating func recordVideoFrame(key: Bool, packets: Int32, nowNs: UInt64, hevc: Bool = false) -> Bool {
            guard directPath, fixedBenchmarkBitrateBps == nil else { return false }
            if packets < 0 {
                // The packetizer may have queued part of the frame. Its
                // keyframe callback can be rate limited. In that case ask
                // capture for one retry, even when the image is static.
                largeKeyframe = hevc ? .hevc : .h264
                let retry = !retriedRefresh && lastKeyframeRequestCallbackNs < nowNs
                retriedRefresh = true
                return retry
            }
            if key && packets > 0 {
                let codec: LargeKeyframeCodec = hevc ? .hevc : .h264
                largeKeyframe = packets >= (hevc ? 96 : 256) ? codec : nil
                retriedRefresh = false
            }
            return false
        }

        mutating func consumeVideoBitrate(refresh: Bool) -> Int? {
            // High-rate forced refreshes can exceed the entire packet queue.
            // Bound this encode only. Preserve the negotiated target and
            // restore it on the next ordinary submission.
            if refresh && largeAVCKeyframe && directPath && fixedBenchmarkBitrateBps == nil {
                let target = min(pendingBitrateBps ?? targetBitrateBps, maxBitrateCapBps)
                let budget = retriedRefresh ? 8_000_000 : 10_000_000
                if target > budget {
                    pendingBitrateBps = target
                    return budget
                }
            }
            let requested = pendingBitrateBps
            pendingBitrateBps = nil
            return requested
        }

        // Reducing the expected frame rate to 12 for every dropped
        // refresh can double a large keyframe and delay the next picture.
        // Until the viewer acknowledges its first picture, keep the
        // startup fallback. Static content and repeated failures also
        // need the original settings.
        func useFasterRefreshRetry(lowLatency: Bool, pixels: Int, settling: Bool,
                                   viewerHasPicture: Bool) -> Bool {
            viewerHasPicture && lowLatency && pixels > 2560 * 1440 && !settling && directPath &&
            fixedBenchmarkBitrateBps == nil && largeKeyframe == .h264 &&
            targetBitrateBps >= 4_000_000 && (1...3).contains(keyFrameDropCount)
        }

        mutating func deferVideoFrame(pending: Int, forceKeyFrame: Bool, encodingKey: Bool = false) -> Bool {
            guard directPath, fixedBenchmarkBitrateBps == nil else { return false }
            let key = forceKeyFrame || pendingKeyFrame
            let hasLargeKey = largeKeyframe != nil
            let limit: Int
            if largeKeyframe == .hevc {
                // Keep enough headroom for another HEVC refresh and shed
                // unencoded frames before older queued packets go stale.
                let budget = TailRTCSession.videoPacketBudget50ms(bitrate: targetBitrateBps)
                limit = key ? min(64, budget) : budget
            } else {
                limit = targetBitrateBps < 4_000_000
                    ? TailRTCSession.videoPacketBudget50ms(bitrate: targetBitrateBps)
                    : (key ? 64 : 320)
            }
            let overlap = encodingKey && (key || hasLargeKey)
            guard overlap || (hasLargeKey && pending >= limit) else { return false }
            waitingForVideoQueue = true
            if forceKeyFrame { pendingKeyFrame = true }
            return true
        }
        #endif
        var cachedRttMs: Double = 0
        var targetBitrateBps: Int = 4_000_000
        var maxBitrateCapBps: Int = 25_000_000
        var fixedBenchmarkBitrateBps: Int?
        var pendingBitrateBps: Int?
        var directPath = false
        var lastInboundActivityNs: UInt64 = 0
        var pendingInboundDCBytes: Int = 0
        var pendingInboundDCItems: Int = 0
        var pacerActive = false
    }

    private static let logger = Logger(subsystem: "com.reddawn.tailremote", category: "TailRTC")
    private static let maxPendingInboundDCBytes = 4 * 1024 * 1024
    private static let maxPendingInboundDCItems: Int = 256
    private static let livenessPollIntervalNs: UInt64 = 1_000_000_000
    private static let connectedInactivityTimeoutNs: UInt64 = 7_500_000_000
    private static let handshakeTimeoutNs: UInt64 = 15_000_000_000

    let encodeLock = NSLock()
    let packetizeLock = NSLock()
    let audioLock = NSLock()
    let stateLock = OSAllocatedUnfairLock(initialState: SessionState())
    let statsLock = OSAllocatedUnfairLock(initialState: VideoStats())
    var isClosed = false
    var packetizeRTC: OpaquePointer?
    var audioRTC: OpaquePointer?
    var opusEncoder: AudioToolboxOpusEncoder?
    var audioRtpTimestamp: UInt32 = 0
    var lastAudioHostTimeNs: UInt64 = 0
    var vtEncoder: OwnedVTEncoder?
    var vtWidth: Int32 = 0
    var vtHeight: Int32 = 0
    var vtWideGamut: Bool = false
    var targetFps: Int = 30
    var lastEncodeTimestampNs: Int64 = 0
    var appliedExpectedFps: Int = 30
    var appliedSettleActive: Bool = false
    var isPostStopSettle: Bool = false
    var isHEVC: Bool = false
    var profileLevel: CFString = kVTProfileLevel_H264_High_5_0
    var contiguousScratch: [UInt8] = []

    @MainActor
    init(useSystemAudioCapture: Bool = true) throws {
        self.useSystemAudioCapture = useSystemAudioCapture
        var cfg = tailrtc_config_t()
        let box = TailRTCCallbackBox(session: self)
        let unmanagedBox = Unmanaged.passRetained(box)
        self.callbackBox = box
        self.callbackBoxPtr = unmanagedBox
        cfg.user_data = unmanagedBox.toOpaque()
        cfg.on_connected = { userData in
            guard let userData else { return }
            let box = Unmanaged<TailRTCCallbackBox>.fromOpaque(userData).takeUnretainedValue()
            guard let session = box.session else { return }
            Task { @MainActor in
                session.handleConnectedFromC()
            }
        }
        cfg.on_disconnected = { userData in
            guard let userData else { return }
            let box = Unmanaged<TailRTCCallbackBox>.fromOpaque(userData).takeUnretainedValue()
            guard let session = box.session else { return }
            Task { @MainActor in
                session.handleDisconnectedFromC()
            }
        }
        cfg.on_request_keyframe = { userData in
            guard let userData else { return }
            let box = Unmanaged<TailRTCCallbackBox>.fromOpaque(userData).takeUnretainedValue()
            guard let session = box.session else { return }
            session.handleKeyframeRequestFromC()
        }
        cfg.on_target_bitrate = { userData, bps in
            guard let userData else { return }
            let box = Unmanaged<TailRTCCallbackBox>.fromOpaque(userData).takeUnretainedValue()
            guard let session = box.session else { return }
            session.refreshCachedRttFromIOThread()
            session.enqueueTargetBitrate(Int(bps))
        }
        cfg.on_datachannel_open = { userData, labelPtr in
            guard let userData else { return }
            let box = Unmanaged<TailRTCCallbackBox>.fromOpaque(userData).takeUnretainedValue()
            guard let session = box.session else { return }
            let labelBytes = labelPtr.map { strlen($0) } ?? 0
            guard session.reserveInboundDCBudget(bytes: labelBytes) else {
                TailRTCSession.logger.warning(
                    "Dropping inbound DataChannel open (\(labelBytes) bytes): pending delivery ceiling reached"
                )
                return
            }
            let label = labelPtr.map { String(cString: $0) } ?? ""
            Task { @MainActor in
                defer { session.releaseInboundDCBudget(bytes: labelBytes) }
                session.handleDataChannelOpenFromC(label)
            }
        }
        cfg.on_datachannel_message = { userData, dataPtr, len in
            guard let userData else { return }
            let box = Unmanaged<TailRTCCallbackBox>.fromOpaque(userData).takeUnretainedValue()
            guard let session = box.session else { return }
            guard len >= 0, len == 0 || dataPtr != nil else { return }
            session.receiveDataChannelMessage(UnsafeRawBufferPointer(start: dataPtr, count: len))
        }
        cfg.max_bitrate_bps = 25_000_000
        cfg.min_bitrate_bps = 300_000
        cfg.mtu = 1200

        guard let created = tailrtc_create(&cfg) else {
            box.detach()
            unmanagedBox.release()
            self.callbackBox = nil
            self.callbackBoxPtr = nil
            throw MediaError("Failed to initialize TailRTC engine.")
        }
        self.rtc = created
        self.packetizeRTC = created
        self.audioRTC = created
        stateLock.withLock { $0.pacerActive = true }
        HTTPTransferPacer.shared.sessionStarted()
    }

    deinit {
        endPacerSessionIfNeeded()
        callbackBox?.detach()
        stateLock.withLock {
            $0.onFrameDropped = nil
            $0.onKeyframeRequest = nil
            $0.onInputDataChannelMessage = nil
            $0.onMicPacket = nil
        }
        if let rtc {
            tailrtc_destroy(rtc)
        }
        vtEncoder?.invalidateAndRelease()
        if let ptr = callbackBoxPtr {
            ptr.release()
        }
    }

    private func endPacerSessionIfNeeded() {
        let shouldEnd = stateLock.withLock { state -> Bool in
            guard state.pacerActive else { return false }
            state.pacerActive = false
            return true
        }
        if shouldEnd {
            HTTPTransferPacer.shared.sessionEnded()
        }
    }

    func armKeyFrame() {
        stateLock.withLock { $0.pendingKeyFrame = true }
    }

    func armKeyFrameAfterDrop() {
        stateLock.withLock {
            $0.pendingKeyFrame = true
            $0.keyFrameDropCount += 1
        }
    }

    func recordQueuedKeyframe() {
        stateLock.withLock { state in
            state.keyFrameDropCount = 0
            #if CC_TAILRTC_VIEWER
            // Set only after the transport accepted a whole keyframe.
            state.queuedKeyFrame = true
            #endif
        }
    }

    #if CC_TAILRTC_VIEWER
    var hasStartupKeyframe: Bool {
        stateLock.withLock { $0.canSendMotion }
    }
    #endif

    func notifyFrameDropped() {
        let callback = stateLock.withLock { $0.onFrameDropped }
        callback?()
    }

    private func updateCachedRttMs(_ rttMs: Double) {
        guard rttMs > 0 else { return }
        stateLock.withLock { $0.cachedRttMs = rttMs }
    }

    private func refreshCachedRttFromIOThread() {
        // Invoked from on_target_bitrate on io_thread.
        let rttMs: Double = packetizeLock.withLock {
            guard let activeRTC = self.packetizeRTC else { return 0.0 }
            var st = tailrtc_stats_t()
            tailrtc_get_stats(activeRTC, &st)
            return st.rtt_ms
        }
        updateCachedRttMs(rttMs)
    }

    private func noteInboundActivity() {
        stateLock.withLock { $0.lastInboundActivityNs = DispatchTime.now().uptimeNanoseconds }
    }

    private func handleKeyframeRequestFromC() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let callback: (() -> Void)? = stateLock.withLock { state in
            let minIntervalNs = max(
                150_000_000,
                min(400_000_000, UInt64(max(0.0, state.cachedRttMs) * 1.5) * 1_000_000)
            )
            guard state.lastKeyframeRequestCallbackNs == 0 ||
                  nowNs &- state.lastKeyframeRequestCallbackNs >= minIntervalNs else { return nil }
            state.pendingKeyFrame = true
            state.lastKeyframeRequestCallbackNs = nowNs
            return state.onKeyframeRequest
        }
        callback?()
    }

    @MainActor
    private func handleConnectedFromC() {
        guard !closed else { return }
        connected = true
        noteInboundActivity()
        stateLock.withLock { $0.pendingKeyFrame = true }
        if negotiationComplete {
            onConnected?()
        } else {
            pendingConnectedCallback = true
        }
    }

    @MainActor
    private func handleDisconnectedFromC() {
        guard !closed else { return }
        livenessTask?.cancel()
        livenessTask = nil
        connected = false
        pendingConnectedCallback = false
        onDisconnected?()
    }

    @MainActor
    private func handleDataChannelOpenFromC(_ label: String) {
        guard !closed else { return }
        noteInboundActivity()
        onDataChannelOpen?(label)
    }

    @MainActor
    private func handleDataChannelMessageFromC(_ data: Data) {
        guard !closed else { return }
        noteInboundActivity()
        #if CC_TAILRTC_VIEWER
        if !firstPictureRate.finished, data == Data("video-ready".utf8), firstPictureRate.finish(), let rtc {
            let ceiling = stateLock.withLock { $0.maxBitrateCapBps }
            tailrtc_set_bitrate_limits(rtc, 300_000, UInt32(ceiling))
        }
        #endif
        onDataChannelMessage?(data)
    }

    func receiveDataChannelMessage(_ raw: UnsafeRawBufferPointer) {
        let bytes = raw.count
        // 麦克风的声音不进键鼠队列，也不占它的预算；长度和速率由接收方自己限制。
        if raw.first == MicPacket.type {
            noteInboundActivity()
            onMicPacket?(raw)
            return
        }
        // 先检查预算，再复制消息。拥塞时只为短释放帧和首帧确认使用预留容量。
        guard reserveInboundDCBudget(bytes: bytes) ||
              (bytes <= 512 && Self.isReleaseOrReady(Data(raw)) && reserveInboundDCBudget(bytes: bytes, priority: true)) else { return }
        let payload = Data(raw)
        if Self.isInputDataChannelPayload(payload) {
            dispatchInputDataChannelMessageFromC(payload, bytes: bytes)
        } else {
            Task { @MainActor in
                defer { self.releaseInboundDCBudget(bytes: bytes) }
                self.handleDataChannelMessageFromC(payload)
            }
        }
    }

    private static func isReleaseOrReady(_ data: Data) -> Bool {
        switch data.first {
        case 3, 6: return true // 鼠标松开、松键
        case 7: return data.count == 17 && (data[3] == 4 || data[3] == 8 || data[4] == 3)
        case 8, 9: return data.count == 10 && (data[1] == 4 || data[1] == 8)
        case 0x7B:
            guard let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            switch m["type"] as? String {
            case "key", "pointer": return m["action"] as? String == "up"
            case "magnify", "rotate": return ["end", "cancel", "cancelled"].contains(m["phase"] as? String ?? "")
            case "wheel": return [4, 8].contains(m["phase"] as? Int ?? 0) || m["momentumPhase"] as? Int == 3
            default: return false
            }
        default: return data == Data("video-ready".utf8)
        }
    }

    private nonisolated func dispatchInputDataChannelMessageFromC(_ data: Data, bytes: Int) {
        if let callback = stateLock.withLock({ $0.onInputDataChannelMessage }) {
            callback(data) { [weak self] in
                self?.releaseInboundDCBudget(bytes: bytes)
            }
        } else {
            // Keep the lightweight backend/test callback compatible when no
            // ActiveSession input queue is attached.
            Task { @MainActor [weak self] in
                defer { self?.releaseInboundDCBudget(bytes: bytes) }
                self?.handleDataChannelMessageFromC(data)
            }
        }
    }

    private static func isInputDataChannelPayload(_ data: Data) -> Bool {
        guard let first = data.first else { return false }
        if first >= 0x01 && first <= 0x0A { return true }
        if data == RemoteInputSource.request { return true }
        guard first == 0x7B,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return false }
        switch type {
        case "pointer", "magnify", "rotate", "smartZoom", "wheel", "key", "text":
            return true
        default:
            return false
        }
    }

    #if CC_TAILRTC_VIEWER
    // After repeated loss of a large first picture, the normal pacing
    // multiplier can keep sending faster than a narrow link will accept.
    // Try one short recovery interval. Never change the configured ceiling.
    struct FirstPictureRate {
        private var startedNs: UInt64?
        private(set) var finished = false

        mutating func tick(nowNs: UInt64, firstNs: UInt64, largeKey: LargeKeyframeCodec?,
                           nacks: UInt64, plis: UInt64, target: Int, ceiling: Int) -> Int? {
            guard !finished else { return nil }
            if let startedNs {
                guard nowNs >= startedNs, nowNs - startedNs >= 4_000_000_000 else { return nil }
                _ = finish()
                return ceiling
            }
            guard firstNs > 0, nowNs >= firstNs else { return nil }
            let age = nowNs - firstNs
            if age >= 5_000_000_000 {
                finished = true
                return nil
            }
            guard let largeKey, nacks > 0, plis >= 2, ceiling >= 4_000_000, target > 2_000_000 else { return nil }
            // Use the existing one-second liveness check. Allow HEVC to
            // recover at the first check after repeated large-picture loss.
            let hevc = largeKey == .hevc
            guard age >= (hevc ? 600_000_000 : 1_500_000_000),
                  target <= (hevc ? 4_000_000 : 3_000_000) else { return nil }
            startedNs = nowNs
            return 2_000_000
        }

        // True only when a temporary rate limit needs to be restored.
        mutating func finish() -> Bool {
            let restore = !finished && startedNs != nil
            finished = true
            return restore
        }
    }
    #endif

    @MainActor
    private func startLivenessWatchdog() {
        livenessTask?.cancel()
        let startedNs = DispatchTime.now().uptimeNanoseconds
        noteInboundActivity()
        var lastRtcpRR: UInt64 = 0
        var lastFeedback: UInt64 = 0
        var sawPeerRTCP = false

        livenessTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.livenessPollIntervalNs)
                guard !Task.isCancelled, let self, !self.closed, let activeRTC = self.rtc else {
                    return
                }
                var st = tailrtc_stats_t()
                tailrtc_get_stats(activeRTC, &st)
                let nowNs = DispatchTime.now().uptimeNanoseconds

                if st.connected == 0 {
                    if !self.connected && nowNs >= startedNs && (nowNs - startedNs) >= Self.handshakeTimeoutNs {
                        self.handleDisconnectedFromC()
                        return
                    }
                    continue
                }

                #if CC_TAILRTC_VIEWER
                if !self.firstPictureRate.finished {
                    let first = self.statsLock.withLock { $0.firstFrameUptimeNs }
                    let (large, rate, ceiling) = self.stateLock.withLock { state in
                        let eligible = state.directPath && state.fixedBenchmarkBitrateBps == nil
                        return (eligible ? state.largeKeyframe : nil, state.targetBitrateBps, state.maxBitrateCapBps)
                    }
                    if let limit = self.firstPictureRate.tick(nowNs: nowNs, firstNs: first, largeKey: large,
                                                              nacks: st.nack_count, plis: st.pli_count,
                                                              target: rate, ceiling: ceiling) {
                        tailrtc_set_bitrate_limits(activeRTC, 300_000, UInt32(limit))
                    }
                }
                #endif
                let feedback = st.pli_count &+ st.fir_count &+ st.nack_count
                if st.rtcp_rr_received != lastRtcpRR || feedback != lastFeedback {
                    if st.rtcp_rr_received > 0 {
                        sawPeerRTCP = true
                    }
                    lastRtcpRR = st.rtcp_rr_received
                    lastFeedback = feedback
                    self.noteInboundActivity()
                    continue
                }

                let lastActivityNs = self.stateLock.withLock { $0.lastInboundActivityNs }
                guard nowNs >= lastActivityNs else { continue }
                let silentNs = nowNs - lastActivityNs
                if sawPeerRTCP && silentNs >= Self.connectedInactivityTimeoutNs {
                    self.handleDisconnectedFromC()
                    return
                }
            }
        }
    }

    private func reserveInboundDCBudget(bytes: Int, priority: Bool = false) -> Bool {
        stateLock.withLock { state in
            let cost = max(bytes, 1)
            let reserved = priority ? 0 : 32
            guard state.pendingInboundDCItems < Self.maxPendingInboundDCItems - reserved,
                  cost <= Self.maxPendingInboundDCBytes - reserved * 512 - state.pendingInboundDCBytes else { return false }
            state.pendingInboundDCItems += 1
            state.pendingInboundDCBytes += cost
            state.lastInboundActivityNs = DispatchTime.now().uptimeNanoseconds
            return true
        }
    }

    private func releaseInboundDCBudget(bytes: Int) {
        stateLock.withLock { state in
            let cost = max(bytes, 1)
            state.pendingInboundDCItems = max(0, state.pendingInboundDCItems - 1)
            state.pendingInboundDCBytes = max(0, state.pendingInboundDCBytes - cost)
        }
    }

    private static func callOfferAPI(
        offerSDP: String,
        hostIPs: [String],
        _ body: (UnsafePointer<CChar>, UnsafePointer<UnsafePointer<CChar>?>?, Int, UnsafeMutablePointer<CChar>, Int) -> Int32
    ) -> (rc: Int32, answerSDP: String) {
        var answerBuf = [CChar](repeating: 0, count: 16_384)
        let cStrings: [UnsafeMutablePointer<CChar>] = hostIPs.compactMap { strdup($0) }
        defer {
            for ptr in cStrings { free(ptr) }
        }
        let cConstPtrs: [UnsafePointer<CChar>?] = cStrings.map { UnsafePointer($0) }
        let rc: Int32 = offerSDP.withCString { offerPtr in
            cConstPtrs.withUnsafeBufferPointer { ipsBuf in
                body(offerPtr, ipsBuf.baseAddress, ipsBuf.count, &answerBuf, answerBuf.count)
            }
        }
        return (rc, rc == 0 ? String(cString: answerBuf) : "")
    }

    // 首次协商和会话中恢复「自动」使用同一上限，手动设置仍限制在 1–50 Mbps。
    static func bitrateCapBps(_ requestedMbps: Int?, direct: Bool) -> Int {
        min(max(requestedMbps ?? (direct ? 40 : 25), 1), 50) * 1_000_000
    }

    @MainActor
    func negotiateOffer(
        _ options: MediaTransportOfferOptions,
        onNegotiated: ((CaptureLimits) async throws -> Void)?
    ) async throws -> MediaTransportAnswerResult {
        guard !closed, let rtc else { throw MediaError("Session closed.") }
        guard !options.hostIPs.isEmpty else {
            throw MediaError("No host IP available for TailRTC negotiation.")
        }

        let capBps = Self.bitrateCapBps(options.maxBitrateMbps, direct: options.direct)
        let fixedBps = options.fixedBenchmarkBitrateBps
        let initialBitrateBps = fixedBps ?? min(capBps, options.direct ? 12_000_000 : 4_000_000)

        let requestedRaw = (options.codec ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let preferredRaw = (options.preferredCodec ?? "H264").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let wantHEVC: Bool
        if requestedRaw == "H265" || requestedRaw == "HEVC" {
            wantHEVC = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        } else if requestedRaw == "AUTO" && (preferredRaw == "H265" || preferredRaw == "HEVC") {
            wantHEVC = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        } else {
            wantHEVC = false
        }

        tailrtc_set_preferred_codec(rtc, wantHEVC ? "H265" : "H264")
        tailrtc_set_tailscale_only(rtc, options.direct ? 0 : 1)
        if let fixedBps {
            tailrtc_set_bitrate_limits(rtc, UInt32(fixedBps), UInt32(fixedBps))
        } else {
            tailrtc_set_bitrate_limits(rtc, 300_000, UInt32(capBps))
        }

        let (rc, answerSDP) = Self.callOfferAPI(offerSDP: options.sdp, hostIPs: options.hostIPs) { offerPtr, ips, count, buf, cap in
            tailrtc_handle_offer(rtc, offerPtr, ips, count, buf, cap)
        }
        guard rc == 0 else {
            throw MediaError("TailRTC failed to negotiate SDP offer (rc=\(rc)).")
        }

        var stats = tailrtc_stats_t()
        tailrtc_get_stats(rtc, &stats)

        let negotiatedHEVC = (stats.negotiated_codec == TAILRTC_CODEC_H265)
        let resolvedProfile: CFString
        let limits: CaptureLimits
        let encName: String

        if negotiatedHEVC {
            resolvedProfile = kVTProfileLevel_HEVC_Main_AutoLevel
            encName = "VideoToolbox HEVC"
            let fmtpStr = withUnsafePointer(to: &stats.negotiated_fmtp) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: 128) { cstr in
                    String(cString: cstr)
                }
            }
            limits = Self.resolveHEVCLimits(fmtp: fmtpStr, verifiedClientLevel: options.hevcLevel)
        } else {
            let profileID = withUnsafePointer(to: &stats.negotiated_profile_level_id) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: 16) { cstr in
                    String(cString: cstr).lowercased()
                }
            }
            (resolvedProfile, limits) = Self.resolveH264ProfileAndLimits(profileID)
            encName = "VideoToolbox Low Latency"
        }

        stateLock.withLock { state in
            state.maxBitrateCapBps = capBps
            state.fixedBenchmarkBitrateBps = fixedBps
            state.directPath = options.direct
            state.targetBitrateBps = initialBitrateBps
            state.pendingBitrateBps = nil
            state.pendingKeyFrame = true
        }
        encodeLock.withLock {
            self.isHEVC = negotiatedHEVC
            self.targetFps = max(1, options.fps)
            self.profileLevel = resolvedProfile
        }
        statsLock.withLock { stats in
            stats.encoderDisplayName = encName
        }

        try await onNegotiated?(limits)
        guard !closed else { throw MediaError("Session closed.") }

        negotiatedHostIPs = options.hostIPs
        if stats.audio_enabled != 0 {
            enableAudioPipeline()
        }

        negotiationComplete = true
        startLivenessWatchdog()
        let fireConnected = pendingConnectedCallback && connected
        pendingConnectedCallback = false
        if fireConnected {
            onConnected?()
        }

        return MediaTransportAnswerResult(sdp: answerSDP, captureLimits: limits)
    }

    @MainActor
    func renegotiateAudio(offerSDP: String) async throws -> String? {
        guard !closed, negotiationComplete, let activeRTC = rtc, !negotiatedHostIPs.isEmpty else {
            return nil
        }

        let (rc, answerSDP) = Self.callOfferAPI(offerSDP: offerSDP, hostIPs: negotiatedHostIPs) { offerPtr, ips, count, buf, cap in
            tailrtc_renegotiate_offer(activeRTC, offerPtr, ips, count, buf, cap)
        }
        guard rc == 0 else {
            throw MediaError("TailRTC failed to renegotiate audio offer (rc=\(rc)).")
        }

        var stats = tailrtc_stats_t()
        tailrtc_get_stats(activeRTC, &stats)
        if stats.audio_enabled != 0 {
            enableAudioPipeline()
        } else {
            disableAudioPipeline()
        }

        return answerSDP
    }

    @MainActor
    func updateStream(maxBitrateMbps: Int?, updateBitrate: Bool, fps: Int?) -> Bool {
        guard !closed, negotiationComplete else { return false }
        let activeRTC = rtc
        if let fps, fps > 0 {
            encodeLock.withLock {
                targetFps = fps
            }
        }
        guard updateBitrate else { return true }
        let newCapBps: Int? = stateLock.withLock { state in
            guard state.fixedBenchmarkBitrateBps == nil else { return nil }
            let capBps = Self.bitrateCapBps(maxBitrateMbps, direct: state.directPath)
            state.maxBitrateCapBps = capBps
            let currentEffectiveBps = state.pendingBitrateBps ?? state.targetBitrateBps
            if currentEffectiveBps > capBps {
                state.targetBitrateBps = capBps
                state.pendingBitrateBps = capBps
            } else if state.targetBitrateBps > capBps {
                state.targetBitrateBps = capBps
            }
            return capBps
        }
        if let newCapBps, let activeRTC {
            #if CC_TAILRTC_VIEWER
            // An explicit stream update supersedes temporary recovery.
            _ = firstPictureRate.finish()
            #endif
            tailrtc_set_bitrate_limits(activeRTC, 300_000, UInt32(newCapBps))
        }
        return true
    }

    @MainActor
    @discardableResult
    func sendDataChannelText(_ text: String) -> Bool {
        guard !closed, let activeRTC = rtc else { return false }
        let utf8 = Array(text.utf8)
        if utf8.isEmpty {
            return tailrtc_send_datachannel(activeRTC, "", 0) == 0
        }
        return utf8.withUnsafeBufferPointer { buf in
            buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buf.count) { cptr in
                tailrtc_send_datachannel(activeRTC, cptr, buf.count) == 0
            }
        }
    }

    private func encoderSnapshot() -> (width: Int, height: Int, frames: Int, fps: Double, totalEncodeSec: Double, avgEncodeMs: Double, name: String) {
        statsLock.withLock { st in
            let elapsedSec = st.lastFrameUptimeNs > st.firstFrameUptimeNs
                ? Double(st.lastFrameUptimeNs - st.firstFrameUptimeNs) / 1_000_000_000.0
                : 0.0
            // 首帧至末帧只有 N−1 个帧间隔，与主机采集帧率口径一致。
            let avgFps = elapsedSec > 0.05 && st.framesEncoded > 1 ? Double(st.framesEncoded - 1) / elapsedSec : 0.0
            let totalEncodeSec = Double(st.totalEncodeNs) / 1_000_000_000.0
            let avgEncodeMs = st.framesEncoded > 0
                ? (Double(st.totalEncodeNs) / 1_000_000.0) / Double(st.framesEncoded)
                : 0.0
            return (st.width, st.height, st.framesEncoded, avgFps, totalEncodeSec, avgEncodeMs, st.encoderDisplayName)
        }
    }

    @MainActor
    func snapshot() async -> MediaTransportSessionSnapshot {
        guard !closed, let rtc else {
            return MediaTransportSessionSnapshot(
                connectionState: "closed",
                iceState: "closed",
                encoder: nil,
                width: nil,
                height: nil,
                framesEncoded: nil,
                fps: nil
            )
        }
        var st = tailrtc_stats_t()
        tailrtc_get_stats(rtc, &st)
        updateCachedRttMs(st.rtt_ms)
        let encSnap = encoderSnapshot()
        return MediaTransportSessionSnapshot(
            connectionState: st.connected != 0 ? "connected" : "connecting",
            iceState: st.ice_connected != 0 ? "connected" : "checking",
            encoder: encSnap.name,
            width: encSnap.width > 0 ? encSnap.width : nil,
            height: encSnap.height > 0 ? encSnap.height : nil,
            framesEncoded: encSnap.frames,
            fps: encSnap.fps
        )
    }

    @MainActor
    func stats(includeExtended: Bool) async -> [String: Any] {
        guard !closed, let rtc else { return [:] }
        var st = tailrtc_stats_t()
        tailrtc_get_stats(rtc, &st)
        updateCachedRttMs(st.rtt_ms)
        let encSnap = encoderSnapshot()
        let currentTargetBps = stateLock.withLock { $0.targetBitrateBps }

        var result: [String: Any] = [
            "encoderImplementation": encSnap.name,
            "powerEfficientEncoder": true,
            "framesPerSecond": encSnap.fps,
            "frameWidth": encSnap.width,
            "frameHeight": encSnap.height,
            "framesEncoded": encSnap.frames,
            "totalEncodeTime": encSnap.totalEncodeSec,
            "avgEncodeMs": encSnap.avgEncodeMs,
            "qualityLimitationReason": "none"
        ]
        if includeExtended {
            result["framesSent"] = Int(st.frames_sent)
            result["keyFramesEncoded"] = Int(st.keyframes_sent)
            result["packetsSent"] = Int(st.packets_sent)
            result["bytesSent"] = Int(st.bytes_sent)
            result["pliCount"] = Int(st.pli_count)
            result["nackCount"] = Int(st.nack_count)
            result["slabDrops"] = st.slab_drops
            result["receiverReportCount"] = st.rtcp_rr_received
            result["retransmittedPacketsSent"] = Int(st.retransmitted_packets_sent)
            result["retransmittedBytesSent"] = Int(st.retransmitted_bytes_sent)
            result["currentRoundTripTime"] = st.rtt_ms / 1000.0
            result["availableOutgoingBitrate"] = Double(st.available_outgoing_bitrate_bps)
            result["targetBitrate"] = Int(st.target_bitrate_bps > 0 ? st.target_bitrate_bps : UInt32(currentTargetBps))
            if st.audio_enabled != 0 || st.audio_packets_sent > 0 {
                result["audioPacketsSent"] = Int(st.audio_packets_sent)
                result["audioBytesSent"] = Int(st.audio_bytes_sent)
            }
        }
        return result
    }

    @MainActor
    func close() {
        guard !closed else { return }
        closed = true
        livenessTask?.cancel()
        livenessTask = nil
        endPacerSessionIfNeeded()
        connected = false
        pendingConnectedCallback = false
        disableAudioPipeline()

        audioLock.withLock {
            audioRTC = nil
        }
        let encoderToInvalidate: OwnedVTEncoder? = encodeLock.withLock {
            isClosed = true
            let enc = vtEncoder
            vtEncoder = nil
            return enc
        }
        encoderToInvalidate?.invalidateAndRelease()
        packetizeLock.withLock {
            packetizeRTC = nil
        }
        let activeRTC = rtc
        rtc = nil
        callbackBox?.detach()
        stateLock.withLock {
            $0.onFrameDropped = nil
            $0.onKeyframeRequest = nil
        }
        if let activeRTC {
            tailrtc_destroy(activeRTC)
        }
        if let ptr = callbackBoxPtr {
            callbackBoxPtr = nil
            callbackBox = nil
            ptr.release()
        }
    }
}
