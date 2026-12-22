import CoreMedia
import os
import ScreenCaptureKit
import VideoToolbox

struct MediaError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// H.264 counts 16x16 macroblocks; HEVC counts luma samples.
struct CaptureLimits {
    let blockSize: Int
    let maxBlocksPerFrame: Int
    let maxBlocksPerSecond: Int

    static let hevcLevels: [Int: CaptureLimits] = [
        90: .init(blockSize: 1, maxBlocksPerFrame: 552960, maxBlocksPerSecond: 16588800),
        93: .init(blockSize: 1, maxBlocksPerFrame: 983040, maxBlocksPerSecond: 33177600),
        120: .init(blockSize: 1, maxBlocksPerFrame: 2228224, maxBlocksPerSecond: 66846720),
        123: .init(blockSize: 1, maxBlocksPerFrame: 2228224, maxBlocksPerSecond: 133693440),
        150: .init(blockSize: 1, maxBlocksPerFrame: 8912896, maxBlocksPerSecond: 267386880),
        153: .init(blockSize: 1, maxBlocksPerFrame: 8912896, maxBlocksPerSecond: 534773760),
        156: .init(blockSize: 1, maxBlocksPerFrame: 8912896, maxBlocksPerSecond: 1069547520),
        180: .init(blockSize: 1, maxBlocksPerFrame: 35651584, maxBlocksPerSecond: 1069547520),
        183: .init(blockSize: 1, maxBlocksPerFrame: 35651584, maxBlocksPerSecond: 2139095040),
        186: .init(blockSize: 1, maxBlocksPerFrame: 35651584, maxBlocksPerSecond: 4278190080)
    ]
}

// Maximum macroblocks per picture and per second from H.264 Table A-1.
struct H264HighLevel {
    let profile: CFString
    let maxBlocks: Int
    let maxBlocksPerSecond: Int
    var captureLimits: CaptureLimits {
        CaptureLimits(blockSize: 16, maxBlocksPerFrame: maxBlocks, maxBlocksPerSecond: maxBlocksPerSecond)
    }
    private init(_ profile: CFString, _ frame: Int, _ second: Int) {
        self.profile = profile
        maxBlocks = frame
        maxBlocksPerSecond = second
    }
    static let formats = [
        "64001e": H264HighLevel(kVTProfileLevel_H264_High_3_0, 1620, 40500),
        "64001f": H264HighLevel(kVTProfileLevel_H264_High_3_1, 3600, 108000),
        "640020": H264HighLevel(kVTProfileLevel_H264_High_3_2, 5120, 216000),
        "640028": H264HighLevel(kVTProfileLevel_H264_High_4_0, 8192, 245760),
        "640029": H264HighLevel(kVTProfileLevel_H264_High_4_1, 8192, 245760),
        "64002a": H264HighLevel(kVTProfileLevel_H264_High_4_2, 8704, 522240),
        "640032": H264HighLevel(kVTProfileLevel_H264_High_5_0, 22080, 589824),
        "640033": H264HighLevel(kVTProfileLevel_H264_High_5_1, 36864, 983040),
        "640034": H264HighLevel(kVTProfileLevel_H264_High_5_2, 36864, 2073600)
    ]
}

final class MediaCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private let transport: TailRTCSession
    private let queue = DispatchQueue(label: "TailRemote.capture", qos: .userInteractive)
    @MainActor private(set) var stream: SCStream?
    @MainActor private var config: SCStreamConfiguration?
    private var nativePixelSize = (width: 2, height: 2)
    private var fps = 60
    private var limits: CaptureLimits!
    private var maxSize: (width: Int, height: Int)?
    private var showCursor = false
    private var queueWideGamut = false
    private var queueColorTransition = false
    private(set) var displayID: CGDirectDisplayID = 0
    #if !TAILREMOTE_RELEASE_APP
    var trace: FrameTrace?
    #endif
    var didStop: (() -> Void)?

    // Capture-queue state.
    private static let settleIntervalsMs = [28, 35, 45, 55, 65, 80, 95, 110, 120]
    private static let initialDropRetryDelayMs = 30
    private static let postStopDropRetryDelayMs = 4
    private static let maxDropRetries = 96
    #if CC_TAILRTC_VIEWER
    // Bound speculative allocations across concurrent sessions, including
    // canceled sessions that may still be inside VideoToolbox. Further
    // sessions follow the ordinary first-frame path without waiting.
    private static let warmupSlots = DispatchSemaphore(value: 3)
    private var attemptedWarmup = false
    private var warmingEncoder = false
    private var requestedDuringWarmup = false
    private var submissionID: UInt64 = 0
    private var pendingSubmission: UInt64?
    #endif
    private var awaitingFirstPicture = true
    private var forceNextKeyframe = false
    private var firstPictureBuffer: CVPixelBuffer?
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastSubmissionNs: Int64 = 0
    private var lastContentFrameNs: Int64 = 0
    private var lastContentHostNs: Int64 = 0
    private var lastFrameWasMotion = false
    private var queueFps: Int = 60
    private var recentMotionIntervalMs: Int = 0
    private var settleFramesRemaining = 0
    private var settleTimer: DispatchSourceTimer?
    private var dropRetriesRemaining = 0
    private var dropRetryTimer: DispatchSourceTimer?
    private var inPostStopPhase = false
    private var activeStreamID: ObjectIdentifier?
    // 主线程查询会话列表或性能面板时，不必排在同步编码任务之后。
    private let captureStats = OSAllocatedUnfairLock(initialState: (count: 0, first: Int64(0), last: Int64(0)))

    deinit {
        settleTimer?.cancel()
        dropRetryTimer?.cancel()
    }

    private func resetCachedPicturesLocked() {
        firstPictureBuffer = nil
        lastPixelBuffer = nil
        #if CC_TAILRTC_VIEWER
        warmingEncoder = false
        requestedDuringWarmup = false
        pendingSubmission = nil
        #endif
    }

    func viewerHasPicture() {
        queue.async {
            self.awaitingFirstPicture = false
            self.firstPictureBuffer = nil
        }
    }

    func stop() {
        queue.async {
            self.cancelSettleTimerLocked()
            self.cancelDropRetryTimerLocked()
            self.inPostStopPhase = false
            self.lastFrameWasMotion = false
            self.lastContentHostNs = 0
            self.resetCachedPicturesLocked()
        }
    }

    @MainActor
    func detachStream() -> SCStream? {
        let current = stream
        stream = nil
        config = nil
        queue.sync {
            self.activeStreamID = nil
            #if CC_TAILRTC_VIEWER
            self.pendingSubmission = nil
            #endif
        }
        return current
    }

    func resetFrameStateForRestart() {
        queue.sync {
            self.cancelSettleTimerLocked()
            self.cancelDropRetryTimerLocked()
            self.inPostStopPhase = false
            self.lastFrameWasMotion = false
            self.lastContentHostNs = 0
            self.resetCachedPicturesLocked()
            self.forceNextKeyframe = true
        }
    }

    @MainActor
    func removeOutput(from stream: SCStream) {
        try? stream.removeStreamOutput(self, type: .screen)
    }

    // Only the host's own redundant startup signal may be coalesced.
    // Viewer requests, loss feedback and display changes stay immediate.
    func requestStartupKeyframe() { requestKeyframe(startup: true) }

    func requestKeyframe() { requestKeyframe(startup: false) }

    private func requestKeyframe(startup: Bool) {
        queue.async {
            guard let image = self.lastPixelBuffer else { return }
            #if CC_TAILRTC_VIEWER
            if self.warmingEncoder {
                if !startup { self.requestedDuringWarmup = true }
                return
            }
            if startup && !self.forceNextKeyframe && self.transport.hasStartupKeyframe { return }
            #endif
            self.dropRetriesRemaining = max(self.dropRetriesRemaining, Self.maxDropRetries)
            self.transport.setPostStopSettle(false)
            self.pushFrameLocked(image, timestampNs: Self.monotonicHostNs(), forceKeyFrame: true)
        }
    }

    private func activeFrameIntervalMsLocked() -> Int {
        let configuredMs = Int(ceil(1000.0 / Double(max(1, queueFps))))
        return max(configuredMs, recentMotionIntervalMs)
    }

    private func postStopQuietDelayMsLocked() -> Int {
        let frameMs = activeFrameIntervalMsLocked()
        return lastFrameWasMotion
            ? max(Self.initialDropRetryDelayMs, frameMs * 2 + 12)
            : Self.initialDropRetryDelayMs
    }

    func noteFrameDropped() {
        queue.async { [weak self] in
            guard let self, self.lastPixelBuffer != nil, self.dropRetriesRemaining > 0 else { return }
            let initialDelayMs = self.postStopQuietDelayMsLocked()
            #if CC_TAILRTC_VIEWER
            // A large picture can take longer to drain than the whole
            // 96 x 4 ms retry budget. Reuse this timer and the original cap.
            let repeatMs = self.inPostStopPhase && self.transport.waitingForVideoQueue
                ? Self.initialDropRetryDelayMs : Self.postStopDropRetryDelayMs
            #else
            let repeatMs = Self.postStopDropRetryDelayMs
            #endif
            let delayMs = self.inPostStopPhase ? repeatMs : initialDelayMs
            self.dropRetriesRemaining -= 1
            self.settleTimer?.cancel()
            self.settleTimer = nil
            self.dropRetryTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + .milliseconds(delayMs), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.dropRetryTimer = nil
                guard let image = self.lastPixelBuffer else { return }
                let nowNs = Self.monotonicHostNs()
                let quietMs = self.postStopQuietDelayMsLocked()
                let isQuiet = self.inPostStopPhase
                    || !self.lastFrameWasMotion
                    || (nowNs - self.lastContentHostNs) >= Int64(quietMs) * 1_000_000
                if isQuiet {
                    self.inPostStopPhase = true
                    self.transport.setPostStopSettle(true)
                }
                self.pushFrameLocked(image, timestampNs: nowNs, forceKeyFrame: false)
                self.scheduleNextSettleLocked()
            }
            self.dropRetryTimer = timer
            timer.resume()
        }
    }

    private static func monotonicHostNs() -> Int64 {
        CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 1_000_000_000, method: .default).value
    }

    private func pushFrameLocked(_ image: CVPixelBuffer, timestampNs: Int64, forceKeyFrame: Bool) {
        #if CC_TAILRTC_VIEWER
        // handleCapturedFrameLocked retains the most recent image and PTS.
        if warmingEncoder { return }
        // A forced frame or retry already uses the most recent pixels.
        pendingSubmission = nil
        #endif
        let stampNs = max(lastSubmissionNs + 1_000_000, timestampNs)
        lastSubmissionNs = stampNs
        transport.pushVideoFrame(image, timestampNs: stampNs, forceKeyFrame: forceKeyFrame,
                                 viewerHasPicture: !awaitingFirstPicture)
    }

    private func cancelSettleTimerLocked() {
        settleTimer?.cancel()
        settleTimer = nil
        settleFramesRemaining = 0
    }

    private func cancelDropRetryTimerLocked() {
        dropRetryTimer?.cancel()
        dropRetryTimer = nil
    }

    private func scheduleNextSettleLocked() {
        settleTimer?.cancel()
        settleTimer = nil
        guard settleFramesRemaining > 0, lastPixelBuffer != nil else {
            settleFramesRemaining = 0
            return
        }
        let step = Self.settleIntervalsMs.count - settleFramesRemaining
        let delayMs = step == 0
            ? max(Self.settleIntervalsMs[0], postStopQuietDelayMsLocked())
            : Self.settleIntervalsMs[step]
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(delayMs), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.settleTimer = nil
            guard self.settleFramesRemaining > 0, let image = self.lastPixelBuffer else {
                self.settleFramesRemaining = 0
                return
            }
            self.settleFramesRemaining -= 1
            self.inPostStopPhase = true
            self.transport.setPostStopSettle(true)
            self.pushFrameLocked(image, timestampNs: Self.monotonicHostNs(), forceKeyFrame: false)
            if self.settleFramesRemaining > 0 {
                self.scheduleNextSettleLocked()
            }
        }
        settleTimer = timer
        timer.resume()
    }

    init(transport: TailRTCSession) {
        self.transport = transport
    }

    @MainActor
    func prepare(displayID: CGDirectDisplayID, fps: Int, limits: CaptureLimits,
                 maxSize: (width: Int, height: Int)? = nil, showCursor: Bool = false) async throws {
        self.fps = fps
        queue.sync {
            self.queueFps = max(1, fps)
            self.recentMotionIntervalMs = 0
            self.captureStats.withLock { $0 = (0, 0, 0) }
        }
        self.limits = limits
        self.maxSize = maxSize
        self.showCursor = showCursor
        self.displayID = displayID
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw MediaError("The selected display is no longer available.")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let (pixelWidth, pixelHeight) = Self.pixelSize(for: display, filter: filter, displayID: displayID)
        let wideGamut = Self.isWideGamutDisplay(displayID)
        let config = SCStreamConfiguration()
        nativePixelSize = (pixelWidth, pixelHeight)
        applyFittedSize(to: config)
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorSpaceName = wideGamut ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.minimumFrameInterval = Self.minimumFrameInterval(for: fps)
        // Keep at most three frames queued. A deeper ScreenCaptureKit queue
        // adds visible latency when encoding or transport briefly falls behind.
        config.queueDepth = 3
        config.showsCursor = showCursor
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        let streamID = ObjectIdentifier(stream)
        queue.sync {
            self.activeStreamID = streamID
            self.queueWideGamut = wideGamut
            self.queueColorTransition = false
        }
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            queue.sync {
                if self.activeStreamID == streamID { self.activeStreamID = nil }
            }
            throw error
        }
        if Task.isCancelled {
            queue.sync {
                if self.activeStreamID == streamID { self.activeStreamID = nil }
            }
            try? stream.removeStreamOutput(self, type: .screen)
            throw CancellationError()
        }
        self.config = config
        self.stream = stream
        #if CC_TAILRTC_VIEWER
        warmStart(width: config.width, height: config.height, wideGamut: wideGamut)
        #endif
    }

    #if CC_TAILRTC_VIEWER
    // Only overlap the very first stream start. The ordinary submit path
    // will recheck the actual image dimensions and color space.
    func warmStart(width: Int, height: Int, wideGamut: Bool) {
        guard let w = Int32(exactly: width), let h = Int32(exactly: height), w > 0, h > 0 else { return }
        queue.async { [weak self] in
            guard let self, !self.attemptedWarmup, self.lastPixelBuffer == nil else { return }
            self.attemptedWarmup = true
            guard Self.warmupSlots.wait(timeout: .now()) == .success else { return }
            self.warmingEncoder = true
            let transport = self.transport
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { MediaCapture.warmupSlots.signal() }
                transport.prepareInitialEncoder(width: w, height: h, wideGamut: wideGamut)
                self?.queue.async { [weak self] in
                    guard let self, self.warmingEncoder else { return }
                    self.warmingEncoder = false
                    let requested = self.requestedDuringWarmup
                    self.requestedDuringWarmup = false
                    guard let image = self.lastPixelBuffer else { return }
                    self.forceNextKeyframe = false
                    self.transport.setPostStopSettle(false)
                    self.pushFrameLocked(image, timestampNs: self.lastContentFrameNs, forceKeyFrame: true)
                    if requested { self.requestKeyframe() }
                }
            }
        }
    }
    #endif

    static func isWideGamutDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        CGDisplayCopyColorSpace(displayID).isWideGamutRGB
    }

    private static func tagColorSpace(_ pixelBuffer: CVPixelBuffer, wideGamut: Bool) {
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferColorPrimariesKey,
            wideGamut ? kCVImageBufferColorPrimaries_P3_D65 : kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_sRGB,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            .shouldPropagate
        )
    }

    @MainActor
    func reprepare(displayID: CGDirectDisplayID) async throws {
        guard let limits else { throw MediaError("Capture stream is not configured.") }
        try await prepare(displayID: displayID, fps: fps, limits: limits, maxSize: maxSize, showCursor: showCursor)
    }

    private static func minimumFrameInterval(for fps: Int) -> CMTime {
        let clamped = max(1, fps)
        return CMTime(value: 85, timescale: CMTimeScale(clamped * 100))
    }

    static func fittedPixelSize(width: Int, height: Int, fps: Int, limits: CaptureLimits,
                                maxSize: (width: Int, height: Int)? = nil) -> (Int, Int) {
        let width = max(2, width / 2 * 2), height = max(2, height / 2 * 2)
        let maxW = (maxSize?.width ?? 0) > 0 ? maxSize!.width : Int.max
        let maxH = (maxSize?.height ?? 0) > 0 ? maxSize!.height : Int.max
        let budget = min(limits.maxBlocksPerFrame, limits.maxBlocksPerSecond / fps)
        func fits(_ w: Int, _ h: Int) -> Bool {
            w <= maxW && h <= maxH &&
                ((w + limits.blockSize - 1) / limits.blockSize) *
                ((h + limits.blockSize - 1) / limits.blockSize) <= budget
        }
        if fits(width, height) { return (width, height) }
        // Search a proportional scale and round each output dimension to even pixels.
        var low = 0.0, high = 1.0
        for _ in 0..<50 {
            let scale = (low + high) / 2
            let w = max(2, Int(Double(width) * scale) / 2 * 2)
            let h = max(2, Int(Double(height) * scale) / 2 * 2)
            if fits(w, h) { low = scale } else { high = scale }
        }
        let w = max(2, Int(Double(width) * low) / 2 * 2)
        let h = max(2, Int(Double(height) * low) / 2 * 2)
        // Use the exact source aspect ratio when it fits in the even pixel grid.
        var a = width, b = height
        while b != 0 { (a, b) = (b, a % b) }
        let unitWidth = width / a * 2, unitHeight = height / a * 2
        let units = min(w / unitWidth, h / unitHeight)
        if units > 0 { return (unitWidth * units, unitHeight * units) }
        return (w, h)
    }

    private func applyFittedSize(to config: SCStreamConfiguration) {
        let (width, height) = Self.fittedPixelSize(width: nativePixelSize.width, height: nativePixelSize.height,
                                                  fps: fps, limits: limits, maxSize: maxSize)
        config.width = width
        config.height = height
    }

    private static func pixelSize(for display: SCDisplay, filter: SCContentFilter, displayID: CGDirectDisplayID) -> (Int, Int) {
        let width: CGFloat
        let height: CGFloat
        if #available(macOS 14.0, *) {
            width = filter.contentRect.width * CGFloat(filter.pointPixelScale)
            height = filter.contentRect.height * CGFloat(filter.pointPixelScale)
        } else if let mode = CGDisplayCopyDisplayMode(displayID) {
            width = CGFloat(mode.pixelWidth)
            height = CGFloat(mode.pixelHeight)
        } else {
            width = CGFloat(display.width)
            height = CGFloat(display.height)
        }
        return (max(2, Int(width.rounded()) / 2 * 2), max(2, Int(height.rounded()) / 2 * 2))
    }

    @MainActor
    func refreshGeometry() async throws {
        guard let stream, let config, displayID != 0 else { return }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else { return }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let (pixelWidth, pixelHeight) = Self.pixelSize(for: display, filter: filter, displayID: displayID)
        let wideGamut = Self.isWideGamutDisplay(displayID)
        let prevColorSpaceName = config.colorSpaceName
        let prevWideGamut = prevColorSpaceName == CGColorSpace.displayP3
        let gamutChanged = wideGamut != prevWideGamut
        nativePixelSize = (pixelWidth, pixelHeight)
        applyFittedSize(to: config)
        config.colorSpaceName = wideGamut ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        if gamutChanged {
            queue.sync { self.queueColorTransition = true }
        }
        do {
            try await stream.updateContentFilter(filter)
            try await stream.updateConfiguration(config)
            if gamutChanged {
                queue.sync {
                    self.queueWideGamut = wideGamut
                    self.queueColorTransition = false
                    self.resetCachedPicturesLocked()
                    self.forceNextKeyframe = true
                }
            }
        } catch {
            config.colorSpaceName = prevColorSpaceName
            if gamutChanged {
                queue.sync { self.queueColorTransition = false }
            }
            throw error
        }
    }

    @MainActor
    func switchDisplay(to newDisplayID: CGDirectDisplayID, fps: Int? = nil, showCursor: Bool? = nil) async throws {
        guard let stream, let config else { throw MediaError("Capture stream is not active.") }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == newDisplayID }) else {
            throw MediaError("Display not found.")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let (pixelWidth, pixelHeight) = Self.pixelSize(for: display, filter: filter, displayID: newDisplayID)
        let wideGamut = Self.isWideGamutDisplay(newDisplayID)
        let prevDisplayID = self.displayID
        let prevNativeSize = self.nativePixelSize
        let prevFps = self.fps
        let prevShowsCursor = config.showsCursor
        let prevColorSpaceName = config.colorSpaceName
        let prevWideGamut = prevColorSpaceName == CGColorSpace.displayP3
        let gamutChanged = wideGamut != prevWideGamut
        self.displayID = newDisplayID
        self.nativePixelSize = (pixelWidth, pixelHeight)
        if let fps {
            self.fps = fps
            config.minimumFrameInterval = Self.minimumFrameInterval(for: fps)
        }
        if let showCursor {
            self.showCursor = showCursor
            config.showsCursor = showCursor
        }
        config.colorSpaceName = wideGamut ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        applyFittedSize(to: config)
        if gamutChanged {
            queue.sync { self.queueColorTransition = true }
        }
        var configUpdated = false
        do {
            try await stream.updateConfiguration(config)
            configUpdated = true
            queue.sync {
                self.queueWideGamut = wideGamut
                self.queueColorTransition = false
                self.queueFps = max(1, self.fps)
                self.recentMotionIntervalMs = 0
                self.cancelSettleTimerLocked()
                self.cancelDropRetryTimerLocked()
                self.resetCachedPicturesLocked()
                self.forceNextKeyframe = true
            }
            try await stream.updateContentFilter(filter)
        } catch {
            self.displayID = prevDisplayID
            self.nativePixelSize = prevNativeSize
            self.fps = prevFps
            self.showCursor = prevShowsCursor
            config.minimumFrameInterval = Self.minimumFrameInterval(for: prevFps)
            config.showsCursor = prevShowsCursor
            applyFittedSize(to: config)
            if configUpdated {
                let appliedColorSpaceName = config.colorSpaceName
                config.colorSpaceName = prevColorSpaceName
                if gamutChanged {
                    queue.sync { self.queueColorTransition = true }
                }
                do {
                    try await stream.updateConfiguration(config)
                    queue.sync {
                        self.queueWideGamut = prevWideGamut
                        self.queueColorTransition = false
                        self.resetCachedPicturesLocked()
                        self.forceNextKeyframe = true
                    }
                } catch {
                    config.colorSpaceName = appliedColorSpaceName
                    queue.sync { self.queueColorTransition = false }
                }
            } else {
                config.colorSpaceName = prevColorSpaceName
                if gamutChanged {
                    queue.sync { self.queueColorTransition = false }
                }
            }
            throw error
        }
    }

    @MainActor
    func update(fps: Int? = nil, showCursor: Bool? = nil) async throws {
        if let fps {
            self.fps = fps
            queue.sync {
                self.queueFps = max(1, fps)
                self.recentMotionIntervalMs = 0
            }
        }
        if let showCursor {
            self.showCursor = showCursor
        }
        guard let stream, let config else { return }
        if let fps {
            applyFittedSize(to: config)
            config.minimumFrameInterval = Self.minimumFrameInterval(for: fps)
        }
        if let showCursor {
            config.showsCursor = showCursor
        }
        try await stream.updateConfiguration(config)
    }

    func pushCapturedFrame(_ image: CVPixelBuffer, timestampNs: Int64, forceKeyFrame: Bool = false) {
        queue.async {
            self.handleCapturedFrameLocked(image, timestampNs: timestampNs, forceKeyFrame: forceKeyFrame)
        }
    }

    private func handleCapturedFrameLocked(_ image: CVPixelBuffer, timestampNs: Int64, forceKeyFrame: Bool) {
        let deltaNs = lastContentFrameNs > 0 ? (timestampNs - lastContentFrameNs) : 0
        let isMotion = lastContentFrameNs > 0 && deltaNs <= 300_000_000
        if deltaNs > 0 && deltaNs <= 60_000_000 {
            recentMotionIntervalMs = Int((deltaNs + 999_999) / 1_000_000)
        }
        lastContentFrameNs = timestampNs
        lastContentHostNs = Self.monotonicHostNs()
        lastFrameWasMotion = isMotion
        lastPixelBuffer = image
        cancelDropRetryTimerLocked()
        inPostStopPhase = false
        transport.setPostStopSettle(false)
        dropRetriesRemaining = Self.maxDropRetries
        if isMotion {
            settleFramesRemaining = Self.settleIntervalsMs.count
            scheduleNextSettleLocked()
        } else {
            cancelSettleTimerLocked()
        }
        let keyframe = forceKeyFrame || forceNextKeyframe
        forceNextKeyframe = false
        #if CC_TAILRTC_VIEWER
        if !keyframe && isMotion && !warmingEncoder &&
            transport.coalesceHighRateCapture(
                pixels: CVPixelBufferGetWidth(image) * CVPixelBufferGetHeight(image),
                capturedNs: timestampNs, nowNs: lastContentHostNs, viewerHasPicture: !awaitingFirstPicture) {
            submitLatestMotionLocked()
            return
        }
        #endif
        pushFrameLocked(image, timestampNs: timestampNs, forceKeyFrame: keyframe)
    }

    #if CC_TAILRTC_VIEWER
    // A single turn on the same serial queue lets already waiting capture
    // callbacks replace obsolete pictures before encoding. Never discard a
    // compressed reference picture or make a caller wait for a frame timer.
    private func submitLatestMotionLocked() {
        guard pendingSubmission == nil else { return }
        submissionID &+= 1
        let id = submissionID
        pendingSubmission = id
        queue.async { [weak self] in
            guard let self, self.pendingSubmission == id else { return }
            self.pendingSubmission = nil
            guard !self.queueColorTransition, let image = self.lastPixelBuffer else { return }
            self.pushFrameLocked(image, timestampNs: self.lastContentFrameNs, forceKeyFrame: false)
        }
    }
    #endif

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard activeStreamID == ObjectIdentifier(stream), !queueColorTransition else { return }
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]], let status = attachments.first?[.status] as? Int else { return }
        let stamp = CMTimeConvertScale(sample.presentationTimeStamp, timescale: 1_000_000_000, method: .default)
        #if !TAILREMOTE_RELEASE_APP
        let entered = trace == nil ? 0 : FrameTrace.nowMs
        let displayed = trace.flatMap { _ in attachments.first?[.displayTime] as? UInt64 }
            .map { CMClockMakeHostTimeFromSystemUnits($0).seconds * 1000 } ?? 0
        #endif
        switch SCFrameStatus(rawValue: status) {
        case .complete, .started:
            guard let image = sample.imageBuffer else {
                #if !TAILREMOTE_RELEASE_APP
                trace?.append("\(Double(stamp.value) / 1_000_000),\(entered),0,\(status),\(displayed)")
                #endif
                return
            }
            if stamp.isValid { recordCapturedFrame(timestampNs: stamp.value) }
            Self.tagColorSpace(image, wideGamut: queueWideGamut)
            if awaitingFirstPicture { firstPictureBuffer = image }
            handleCapturedFrameLocked(image, timestampNs: stamp.value, forceKeyFrame: false)
        case .idle:
            guard stamp.value - lastSubmissionNs >= 250_000_000, let image = firstPictureBuffer else {
                #if !TAILREMOTE_RELEASE_APP
                trace?.append("\(Double(stamp.value) / 1_000_000),\(entered),0,\(status),\(displayed)")
                #endif
                return
            }
            let keyframe = forceNextKeyframe
            forceNextKeyframe = false
            pushFrameLocked(image, timestampNs: stamp.value, forceKeyFrame: keyframe)
        default:
            cancelSettleTimerLocked()
            cancelDropRetryTimerLocked()
            resetCachedPicturesLocked()
            #if !TAILREMOTE_RELEASE_APP
            trace?.append("\(Double(stamp.value) / 1_000_000),\(entered),0,\(status),\(displayed)")
            #endif
            return
        }
        #if !TAILREMOTE_RELEASE_APP
        trace?.append("\(Double(stamp.value) / 1_000_000),\(entered),\(FrameTrace.nowMs),\(status),\(displayed)")
        #endif
    }

    func recordCapturedFrame(timestampNs: Int64) {
        captureStats.withLock { stats in
            if stats.count == 0 { stats.first = timestampNs }
            stats.count += 1
            stats.last = timestampNs
        }
    }

    @MainActor
    func metrics() -> (requestedFPS: Int, captureFPS: Double, width: Int, height: Int, framesCaptured: Int) {
        let snapshot = captureStats.withLock { $0 }
        let elapsed = snapshot.last > snapshot.first ? Double(snapshot.last - snapshot.first) / 1_000_000_000.0 : 0
        let actual = elapsed > 0.05 ? Double(snapshot.count - 1) / elapsed : 0
        return (fps, actual, nativePixelSize.width, nativePixelSize.height, snapshot.count)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let stoppedID = ObjectIdentifier(stream)
        queue.async { [weak self] in
            guard let self, self.activeStreamID == stoppedID else { return }
            self.activeStreamID = nil
            self.cancelSettleTimerLocked()
            self.cancelDropRetryTimerLocked()
            self.resetCachedPicturesLocked()
            NSLog("Screen capture stopped: %@", error.localizedDescription)
            self.didStop?()
        }
    }
}
