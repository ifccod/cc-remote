import AppKit
import CoreGraphics
import Foundation

struct MediaTransportOfferOptions {
    var sdp: String
    var fps: Int
    var maxBitrateMbps: Int? = nil
    var codec: String? = nil
    var preferredCodec: String? = nil
    var hevcLevel: Int? = nil
    var audio: Bool = false
    var hostIPs: [String]
    var direct: Bool = false
    var fixedBenchmarkBitrateBps: Int? = nil
}

struct MediaTransportAnswerResult {
    let sdp: String
    let captureLimits: CaptureLimits
}

struct MediaTransportSessionSnapshot {
    let connectionState: String
    let iceState: String
    let encoder: String?
    let width: Int?
    let height: Int?
    let framesEncoded: Int?
    let fps: Double?
}

@MainActor
final class MediaEngine {
    private let backend: TailRTCBackend
    private var sessions: [String: ActiveSession] = [:]
    private var activity: NSObjectProtocol?
    private nonisolated(unsafe) var screenWakeObserver: NSObjectProtocol?
    private nonisolated(unsafe) var appActivationObserver: NSObjectProtocol?
    private var activeApp: NSRunningApplication?
    private nonisolated(unsafe) var displayReconfigRegistered = false
    private var captureRestartTask: Task<Void, Never>?
    var onAllSessionsClosed: (() -> Void)?
    var onSessionCountChanged: ((Int) -> Void)?
    /// 把系统屏幕编号换成接口使用的标识。
    var displayKey: ((CGDirectDisplayID) -> String?)?

    deinit {
        if let observer = screenWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            screenWakeObserver = nil
        }
        if let observer = appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appActivationObserver = nil
        }
        if displayReconfigRegistered {
            CGDisplayRemoveReconfigurationCallback(
                Self.displayReconfigurationCallback,
                Unmanaged.passUnretained(self).toOpaque()
            )
            displayReconfigRegistered = false
        }
    }

    private func startDisplayObservers() {
        if screenWakeObserver == nil {
            screenWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleCaptureRestart()
                }
            }
        }
        if appActivationObserver == nil {
            activeApp = NSWorkspace.shared.frontmostApplication
            appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                Task { @MainActor [weak self] in self?.appActivated(app) }
            }
        }
        if !displayReconfigRegistered {
            let status = CGDisplayRegisterReconfigurationCallback(
                Self.displayReconfigurationCallback,
                Unmanaged.passUnretained(self).toOpaque()
            )
            if status == .success {
                displayReconfigRegistered = true
            }
        }
    }

    private func stopDisplayObservers() {
        captureRestartTask?.cancel()
        captureRestartTask = nil
        if let observer = screenWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            screenWakeObserver = nil
        }
        if let observer = appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appActivationObserver = nil
        }
        if displayReconfigRegistered {
            CGDisplayRemoveReconfigurationCallback(
                Self.displayReconfigurationCallback,
                Unmanaged.passUnretained(self).toOpaque()
            )
            displayReconfigRegistered = false
        }
    }

    private nonisolated static let displayReconfigurationCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard let userInfo, !flags.contains(.beginConfigurationFlag) else { return }
        let relevant: CGDisplayChangeSummaryFlags = [
            .addFlag, .removeFlag, .enabledFlag, .disabledFlag, .mirrorFlag, .unMirrorFlag
        ]
        guard !flags.intersection(relevant).isEmpty else { return }
        let engine = Unmanaged<MediaEngine>.fromOpaque(userInfo).takeUnretainedValue()
        Task { @MainActor [weak engine] in
            engine?.scheduleCaptureRestart()
        }
    }

    private func scheduleCaptureRestart() {
        guard !sessions.isEmpty else { return }
        captureRestartTask?.cancel()
        captureRestartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled, !self.sessions.isEmpty else { return }
            await self.restartActiveCaptures()
        }
    }

    private func restartActiveCaptures() async {
        let activeSessions = Array(sessions)
        for (id, session) in activeSessions {
            guard !Task.isCancelled, sessions[id] === session else { continue }
            await session.restartCapture()
        }
    }

    private func updateActivity() {
        PlatformPower.setSessionActive(!sessions.isEmpty)
        onSessionCountChanged?(sessions.count)
        if sessions.isEmpty {
            stopDisplayObservers()
            if let token = activity {
                ProcessInfo.processInfo.endActivity(token)
                activity = nil
            }
        } else {
            startDisplayObservers()
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .latencyCritical],
                    reason: "Active TailRemote remote desktop session"
                )
            }
        }
    }

    init(backend: TailRTCBackend = TailRTCBackend(useSystemAudioCapture: true)) {
        self.backend = backend
    }

    var supportedCodecs: [String] { backend.supportedCodecs }
    var sessionCount: Int { sessions.count }
    func usesDisplay(_ id: CGDirectDisplayID) -> Bool { sessions.values.contains { $0.displayID == id } }
    var lastSessionError: String?

    func sessionSummaries() async -> [[String: Any]] {
        var summaries: [[String: Any]] = []
        for (id, session) in Array(sessions).insertionSorted(by: { $0.key < $1.key }) {
            let snap = await session.transport.snapshot()
            guard sessions[id] === session else { continue }
            let capture = session.capture.metrics()
            var summary: [String: Any] = [
                "id": id,
                "direct": session.direct,
                "connectionState": snap.connectionState,
                "iceState": snap.iceState,
                "captureFPS": capture.captureFPS,
                "requestedFPS": capture.requestedFPS,
                "captureWidth": capture.width,
                "captureHeight": capture.height
            ]
            if let encoder = snap.encoder { summary["encoder"] = encoder; summary["encoderImplementation"] = encoder }
            if let width = snap.width { summary["width"] = width; summary["streamWidth"] = width }
            if let height = snap.height { summary["height"] = height; summary["streamHeight"] = height }
            if let framesEncoded = snap.framesEncoded { summary["framesEncoded"] = framesEncoded }
            if let fps = snap.fps { summary["fps"] = fps; summary["encodedFPS"] = fps }
            if !session.direct, let viewerID = session.viewer?.ID,
               let path = TSAccess.connectionPath(for: viewerID, fallback: session.viewer?.networkPath) {
                summary["networkPath"] = path
            }
            summaries.append(summary)
        }
        return summaries
    }

    func isControlled(by nodeID: String) -> Bool {
        sessions.values.contains { $0.viewer?.ID == nodeID }
    }

    func hasViewer(address: String?) -> Bool {
        guard let address else { return false }
        return sessions.values.contains { $0.viewer?.TailscaleIPs?.contains(address) == true }
    }

    func endDirectViewers() {
        var ids: [String] = []
        for (id, session) in sessions where session.direct { ids.append(id) }
        for id in ids { close(sessionID: id) }
    }

    func endViewers(address: String?) {
        guard let address else { return }
        for (id, session) in sessions where session.viewer?.TailscaleIPs?.contains(address) == true {
            session.notifyDirectionChange()
            close(sessionID: id)
        }
    }

    enum SessionAccess {
        case notFound
        case allowed
        case forbidden
    }

    func sessionAccess(sessionID: String, callerIP: String?, direct: Bool) -> SessionAccess {
        guard let session = sessions[sessionID] else { return .notFound }
        guard session.direct == direct, let callerIP else { return .forbidden }
        if session.ownerClientIP == callerIP { return .allowed }
        if session.viewer?.TailscaleIPs?.contains(where: { $0.lowercased() == callerIP }) == true {
            return .allowed
        }
        return .forbidden
    }

    func answer(sdp: String, displayID: CGDirectDisplayID, fps: Int, maxBitrateMbps: Int? = nil, showCursor: Bool = false, codec: String?,
                preferredCodec: String? = nil, hevcLevel: Int? = nil, maxCaptureSize: (width: Int, height: Int)? = nil, audio: Bool, hostIPs: [String], viewer: TSAccess.Node?, direct: Bool = false, ownerClientIP: String? = nil, switchDirection: Bool, clientID: String? = nil, pairingDeviceID: String? = nil, trace: Bool = false) async throws -> (sessionID: String, sdp: String) {
        let id = UUID().uuidString
        let transport = try backend.makeSession()
        let capture = MediaCapture(transport: transport)
        #if !TAILREMOTE_RELEASE_APP
        if trace, FrameTrace.directory != nil {
            capture.trace = FrameTrace(file: id + ".capture.csv", columns: "ptsMs,callbackMs,returnedMs,status,displayMs")
        }
        #endif
        let session = ActiveSession(
            transport: transport,
            capture: capture,
            displayID: displayID,
            viewer: viewer,
            direct: direct,
            ownerClientIP: ownerClientIP,
            clientID: clientID,
            pairingDeviceID: pairingDeviceID
        )
        session.didFinish = { [weak self] in Task { @MainActor in self?.close(sessionID: id) } }
        session.didCaptureStop = { [weak self] in self?.scheduleCaptureRestart() }
        session.didStart = { [weak self] in self?.lastSessionError = nil }
        session.didFail = { [weak self] error in self?.lastSessionError = error.localizedDescription }
        session.didAct = { [weak self, weak session] click in
            if let self, let session { self.userActed(session, click: click) }
        }
        session.wireCallbacks()

        sessions[id] = session
        updateActivity()
        do {
            // The opposite host can see this reservation before either side starts capture.
            if let viewer {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    PeerDiscovery.checkControlDirection(viewer, switchDirection: switchDirection) { err in
                        if let err { cont.resume(throwing: err) } else { cont.resume() }
                    }
                }
            }
            guard sessions[id] != nil else { throw MediaError("Session closed.") }

            // Reproducible comparison arm. User sessions use WebRTC's live estimate.
            #if !TAILREMOTE_RELEASE_APP
            let fixedRateBps: Int? = capture.trace != nil &&
                ProcessInfo.processInfo.environment["TAILREMOTE_BENCHMARK_RATE"] == "fixed-6m" ? 6_000_000 : nil
            #else
            let fixedRateBps: Int? = nil
            #endif
            let options = MediaTransportOfferOptions(
                sdp: sdp,
                fps: fps,
                maxBitrateMbps: maxBitrateMbps,
                codec: codec,
                preferredCodec: preferredCodec,
                hevcLevel: hevcLevel,
                audio: audio,
                hostIPs: hostIPs,
                direct: direct,
                fixedBenchmarkBitrateBps: fixedRateBps
            )
            let result = try await transport.negotiateOffer(options) { limits in
                session.startPreparing(displayID: displayID, fps: fps, limits: limits, maxSize: maxCaptureSize, showCursor: showCursor)
            }
            guard sessions[id] != nil else { throw MediaError("Session closed.") }
            if let clientID, !clientID.isEmpty {
                closeOtherClients(keeping: clientID, excluding: id)
            }
            return (id, result.sdp)
        } catch {
            close(sessionID: id)
            throw error
        }
    }

    func updateStream(sessionID: String, maxBitrateMbps: Int?, updateBitrate: Bool, fps: Int?, showCursor: Bool? = nil) async throws -> Bool {
        guard let session = sessions[sessionID] else { return false }
        if fps != nil || showCursor != nil {
            return try await session.serializedSwitch { [weak self] in
                guard let self, self.sessions[sessionID] === session else { return false }
                guard session.transport.updateStream(maxBitrateMbps: maxBitrateMbps, updateBitrate: updateBitrate, fps: fps) else {
                    return false
                }
                try await session.waitUntilPrepared()
                guard self.sessions[sessionID] === session else { return false }
                try await session.capture.update(fps: fps, showCursor: showCursor)
                return true
            }
        }
        return session.transport.updateStream(maxBitrateMbps: maxBitrateMbps, updateBitrate: updateBitrate, fps: fps)
    }

    func switchDisplay(sessionID: String, displayID: CGDirectDisplayID, maxBitrateMbps: Int?, updateBitrate: Bool,
                       fps: Int?, showCursor: Bool? = nil) async throws -> Bool {
        guard let session = sessions[sessionID] else { return false }
        return try await session.serializedSwitch { [weak self] in
            guard let self, self.sessions[sessionID] === session else { return false }
            try await session.waitUntilPrepared()
            guard self.sessions[sessionID] === session else { return false }
            if session.capture.stream == nil {
                try await session.startMissingStream(displayID: displayID, fps: fps, showCursor: showCursor)
            } else {
                try await session.capture.switchDisplay(to: displayID, fps: fps, showCursor: showCursor)
            }
            guard self.sessions[sessionID] === session else { return false }
            guard session.transport.updateStream(maxBitrateMbps: maxBitrateMbps, updateBitrate: updateBitrate, fps: fps) else {
                return false
            }
            session.setDisplay(displayID)
            return true
        }
    }

    func refreshDisplayGeometry(displayID: CGDirectDisplayID) async {
        for (id, session) in Array(sessions) where session.displayID == displayID {
            _ = try? await session.serializedSwitch { [weak self] in
                guard let self, self.sessions[id] === session else { return }
                try await session.waitUntilPrepared()
                guard self.sessions[id] === session else { return }
                try await session.capture.refreshGeometry()
            }
        }
    }

    private func appActivated(_ app: NSRunningApplication) {
        let replaced = activeApp
        activeApp = app
        guard let url = app.bundleURL else { return }
        let now = ProcessInfo.processInfo.systemUptime
        for session in sessions.values {
            guard let action = session.lastAction, now - action.time < WindowFollow.inputWindow else { continue }
            // 点桌面空白处也会激活访达；访达只认 Dock 图标和键盘切换。
            if action.click, app.bundleIdentifier == "com.apple.finder" { continue }
            followWindow(of: url, replacing: replaced, session: session)
        }
    }

    private func userActed(_ session: ActiveSession, click: CGPoint?) {
        session.lastAction = (ProcessInfo.processInfo.systemUptime, click != nil)
        guard let click else { return }
        // 新的点击说明用户已在做别的事，放弃上一次还没完成的跟随。
        session.followTask?.cancel()
        Task { @MainActor [weak self, weak session] in
            let app = await Task.detached(priority: .userInitiated) { WindowFollow.dockApp(at: click) }.value
            if let self, let session, let app { self.followWindow(of: app, session: session) }
        }
    }

    /// 应用窗口连续两次都只出现在同一块别的屏上，才通知控制端切过去。
    private func followWindow(of app: URL, replacing replaced: NSRunningApplication? = nil, session: ActiveSession) {
        session.followTask?.cancel()
        let current = session.displayID
        let path = app.standardizedFileURL.path
        session.followTask = Task { @MainActor [weak self, weak session] in
            var previous: CGDirectDisplayID?
            for delay in WindowFollow.delaysMs {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, let self, let session, session.displayID == current,
                      self.sessions.values.contains(where: { $0 === session }) else { return }
                guard let front = NSWorkspace.shared.frontmostApplication,
                      front.bundleURL?.standardizedFileURL.path == path else { previous = nil; continue }
                let displays = NSScreen.screens.compactMap(\.platformDisplayID).map { (id: $0, bounds: CGDisplayBounds($0)) }
                let target = WindowFollow.target(windows: WindowFollow.windows(of: front.processIdentifier),
                                                 current: current, displays: displays)
                guard let target, target == previous else { previous = target; continue }
                // 退出或隐藏上一个应用后，系统自动激活的应用不是用户点开的。
                if replaced?.isTerminated == true || replaced?.isHidden == true { return }
                // 同一控制端已有另一个窗口在看那块屏，就不必再切。
                let watched = self.sessions.values.contains { (other: ActiveSession) -> Bool in
                    guard other !== session, other.displayID == target, let ip = other.ownerClientIP else { return false }
                    return ip == session.ownerClientIP
                }
                if !watched, let key = self.displayKey?(target) {
                    session.sendMessage(WindowFollow.message(displayKey: key))
                }
                return
            }
        }
    }

    func broadcast(_ text: String) {
        for session in sessions.values {
            session.sendMessage(text)
        }
    }

    func enableAudio(sessionID: String, sdp: String) async throws -> String? {
        guard let session = sessions[sessionID] else { return nil }
        guard let answer = try await session.transport.renegotiateAudio(offerSDP: sdp) else { return nil }
        guard sessions[sessionID] != nil else { return nil }
        return answer
    }

    func stats(sessionID: String, local: Bool = false) async -> [String: Any]? {
        guard let session = sessions[sessionID] else { return nil }
        #if !TAILREMOTE_RELEASE_APP
        let tracing = session.capture.trace != nil
        #else
        let tracing = false
        #endif
        // 仅已授权的本机诊断和测试追踪可读取发送端网络计数。
        var result = await session.transport.stats(includeExtended: local || tracing)
        guard sessions[sessionID] === session else { return nil }
        let capture = session.capture.metrics()
        // 以会话内单调时间做差，不把信令往返抖动计入主机帧率。
        result["sampleSeconds"] = ProcessInfo.processInfo.systemUptime - session.startedAt
        result["framesCaptured"] = capture.framesCaptured
        result["captureFPS"] = capture.captureFPS
        result["requestedFPS"] = capture.requestedFPS
        result["captureWidth"] = capture.width
        result["captureHeight"] = capture.height
        if let encoded = result["framesPerSecond"] { result["encodedFPS"] = encoded }
        if let width = result["frameWidth"] { result["streamWidth"] = width }
        if let height = result["frameHeight"] { result["streamHeight"] = height }
        if !session.direct, let viewerID = session.viewer?.ID,
           let path = TSAccess.connectionPath(for: viewerID, fallback: session.viewer?.networkPath) {
            result["networkPath"] = path
        }
        #if !TAILREMOTE_RELEASE_APP
        if tracing {
            result["hostMonoMs"] = FrameTrace.nowMs
            result["hostWallMs"] = Date().timeIntervalSince1970 * 1000
        }
        #endif
        return result
    }

    private func closeOtherClients(keeping clientID: String, excluding currentID: String) {
        let displaced = sessions.compactMap { (sessionID, session) -> (String, ActiveSession)? in
            guard sessionID != currentID, session.clientID != clientID else { return nil }
            return (sessionID, session)
        }
        for (sessionID, session) in displaced {
            session.sendMessage("session-replaced")
            close(sessionID: sessionID)
        }
    }

    func close(sessionID: String) {
        let removed = sessions.removeValue(forKey: sessionID)
        removed?.shutdown()
        updateActivity()
        if removed != nil && sessions.isEmpty {
            onAllSessionsClosed?()
        }
    }

    func closeSessions(pairingDeviceID: String) {
        let ids = sessions.compactMap { id, session in
            Self.sessionMatchesPairing(session.pairingDeviceID, revokedDeviceID: pairingDeviceID) ? id : nil
        }
        for id in ids {
            // 不说一声，控制端的画面会一直停着，等媒体超时才知道。
            sessions[id]?.sendMessage("pairing-revoked")
            close(sessionID: id)
        }
    }

    #if !TAILREMOTE_RELEASE_APP
    /// 测试用：登记一个已协商好的会话，不采集屏幕，也不接收键鼠。
    func adoptForTesting(_ transport: TailRTCSession, sessionID: String, pairingDeviceID: String?) {
        sessions[sessionID] = ActiveSession(transport: transport, capture: MediaCapture(transport: transport), displayID: 0,
                                            viewer: nil, direct: true, ownerClientIP: "127.0.0.1", pairingDeviceID: pairingDeviceID)
    }
    #endif

    func setControllerHost(_ host: String, sessionID: String) { sessions[sessionID]?.controllerHost = host }

    // 控制端在 offer 中报告自己主机的配对指纹，用于阻止被控端反过来控制它（画面无限嵌套）。
    func isControlled(byHost host: String) -> Bool { sessions.values.contains { $0.controllerHost == host } }

    static func sessionMatchesPairing(_ sessionDeviceID: String?, revokedDeviceID: String) -> Bool {
        sessionDeviceID == revokedDeviceID
    }
}

// 网络线程可能在解除回调前就取走了闭包。关闭与实际投递必须在同一队列上判定。
final class SessionInputQueue: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.reddawn.tailremote.input", qos: .userInteractive)
    private var closed = false
    private enum Action {
        case input(() -> Void)
        case main(@MainActor () -> Void)
    }
    private typealias Item = (action: Action, release: () -> Void)
    private var waitingForMain = false
    private var pending: [Item] = []

    func enqueue(release: @escaping () -> Void, _ deliver: @escaping () -> Void) {
        queue.async { self.submit((.input(deliver), release)) }
    }

    func enqueueOnMain(release: @escaping () -> Void, _ deliver: @escaping @MainActor () -> Void) {
        queue.async { self.submit((.main(deliver), release)) }
    }

    // A language change must finish before the next character. The main
    // thread can synchronously close this queue, so never wait on it here.
    // Pending items retain their existing transport budget until released.
    private func submit(_ item: Item) {
        guard !closed else { item.release(); return }
        if waitingForMain { pending.append(item); return }
        switch item.action {
        case .input(let action):
            action()
            item.release()
        case .main(let action):
            waitingForMain = true
            DispatchQueue.main.async {
                if self.queue.sync(execute: { !self.closed }) { action() }
                item.release()
                self.queue.async {
                    self.waitingForMain = false
                    while !self.waitingForMain && !self.pending.isEmpty {
                        self.submit(self.pending.removeFirst())
                    }
                }
            }
        }
    }

    func close(_ releaseHeld: () -> Void) {
        queue.sync {
            guard !closed else { return }
            closed = true
            for item in pending { item.release() }
            pending.removeAll()
            releaseHeld()
        }
    }
}

@MainActor
private final class ActiveSession {
    private static let pictureReady = "video-ready".data(using: .utf8)!
    private static let requestKeyframe = "request-keyframe".data(using: .utf8)!

    let startedAt = ProcessInfo.processInfo.systemUptime
    let transport: TailRTCSession
    let capture: MediaCapture
    private(set) var displayID: CGDirectDisplayID
    let viewer: TSAccess.Node?
    let direct: Bool
    let ownerClientIP: String?
    let clientID: String?
    let pairingDeviceID: String?
    var controllerHost: String?
    private let controls: PlatformInputSession
    private let inputQueue = SessionInputQueue()
    private let mic = MicPlayer()

    var didFinish: (() -> Void)?
    var didCaptureStop: (() -> Void)?
    var didStart: (() -> Void)?
    var didFail: ((Error) -> Void)?
    var didAct: ((CGPoint?) -> Void)?
    var lastAction: (time: TimeInterval, click: Bool)?
    var followTask: Task<Void, Never>?

    private var connected = false
    private var captureStarted = false
    private var closed = false
    private var prepareTask: Task<Void, Error>?
    private var lastSwitchTask: Task<Void, Never>?
    private var cursorTask: Task<Void, Never>?
    private var lastCursorShape: String = "default"

    init(transport: TailRTCSession, capture: MediaCapture, displayID: CGDirectDisplayID, viewer: TSAccess.Node?, direct: Bool, ownerClientIP: String? = nil, clientID: String? = nil, pairingDeviceID: String? = nil) {
        self.transport = transport
        self.capture = capture
        self.displayID = displayID
        self.viewer = viewer
        self.direct = direct
        self.ownerClientIP = ownerClientIP
        self.clientID = clientID
        self.pairingDeviceID = pairingDeviceID
        self.controls = PlatformInputSession(display: displayID, inputQueue: inputQueue.queue)
    }

    func setDisplay(_ newDisplayID: CGDirectDisplayID) {
        displayID = newDisplayID
        inputQueue.queue.sync {
            controls.setDisplay(newDisplayID)
        }
    }

    func serializedSwitch<T>(_ body: @escaping @MainActor () async throws -> T) async throws -> T {
        let previous = lastSwitchTask
        let task = Task<T, Error> { @MainActor in
            _ = await previous?.value
            return try await body()
        }
        lastSwitchTask = Task { @MainActor in
            _ = try? await task.value
        }
        return try await task.value
    }

    func startPreparing(displayID: CGDirectDisplayID, fps: Int, limits: CaptureLimits, maxSize: (width: Int, height: Int)? = nil, showCursor: Bool) {
        prepareTask = Task { @MainActor [weak self] in
            guard let self, !self.closed else { throw MediaError("Session closed.") }
            do {
                try await self.capture.prepare(displayID: displayID, fps: fps, limits: limits, maxSize: maxSize, showCursor: showCursor)
                guard !self.closed, let stream = self.capture.stream else {
                    if let orphan = self.capture.detachStream() {
                        self.capture.removeOutput(from: orphan)
                    }
                    throw MediaError("Session closed.")
                }
                try await stream.startCapture()
                if self.closed {
                    try? await stream.stopCapture()
                    let detached = self.capture.detachStream() ?? stream
                    self.capture.removeOutput(from: detached)
                    throw MediaError("Session closed.")
                }
                self.captureStarted = true
                if self.connected {
                    self.capture.requestStartupKeyframe()
                    self.didStart?()
                }
            } catch {
                if !self.closed {
                    self.didFail?(error)
                    NSLog("Capture start failed: %@", error.localizedDescription)
                    self.didFinish?()
                }
                throw error
            }
        }
    }

    func waitUntilPrepared() async throws {
        try await prepareTask?.value
    }

    func restartCapture() async {
        guard !closed, prepareTask != nil else { return }
        _ = try? await serializedSwitch { [weak self] in
            guard let self, !self.closed, self.prepareTask != nil else { return }
            try await self.waitUntilPrepared()
            guard !self.closed else { return }
            try await self.recreateCaptureStream()
        }
    }

    func startMissingStream(displayID: CGDirectDisplayID, fps: Int?, showCursor: Bool?) async throws {
        guard !closed else { throw MediaError("Session closed.") }
        if fps != nil || showCursor != nil {
            try await capture.update(fps: fps, showCursor: showCursor)
        }
        capture.resetFrameStateForRestart()
        try await createAndStartStream(displayID: displayID)
    }

    private func createAndStartStream(displayID: CGDirectDisplayID) async throws {
        do {
            try await capture.reprepare(displayID: displayID)
            guard !closed, let newStream = capture.stream else {
                if let orphan = capture.detachStream() {
                    capture.removeOutput(from: orphan)
                }
                return
            }
            try await newStream.startCapture()
            if closed {
                try? await newStream.stopCapture()
                let detached = capture.detachStream() ?? newStream
                capture.removeOutput(from: detached)
                return
            }
            captureStarted = true
        } catch {
            if let failed = capture.detachStream() {
                capture.removeOutput(from: failed)
            }
            throw error
        }
    }

    private func recreateCaptureStream() async throws {
        if let oldStream = capture.detachStream() {
            if captureStarted {
                captureStarted = false
                try? await oldStream.stopCapture()
            }
            capture.removeOutput(from: oldStream)
        }
        capture.resetFrameStateForRestart()
        guard !closed else { return }

        let retryDelaysMs = [0, 350, 750, 1500]
        var lastError: Error?
        for delayMs in retryDelaysMs {
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !closed else { return }
            do {
                try await createAndStartStream(displayID: displayID)
                return
            } catch {
                lastError = error
            }
        }
        if let lastError, !closed {
            didFail?(lastError)
            NSLog("Screen capture restart failed: %@", lastError.localizedDescription)
            didFinish?()
        }
    }

    func wireCallbacks() {
        capture.didStop = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                self.didCaptureStop?()
            }
        }
        let capture = self.capture
        transport.onFrameDropped = { [weak capture] in
            capture?.noteFrameDropped()
        }
        transport.onKeyframeRequest = { [weak capture] in
            capture?.requestKeyframe()
        }
        transport.onConnected = { [weak self] in
            guard let self, !self.closed, !self.connected else { return }
            self.connected = true
            self.startCursorPolling()
            if self.captureStarted {
                self.capture.requestStartupKeyframe()
                self.didStart?()
            }
        }
        transport.onDisconnected = { [weak self] in
            self?.didFinish?()
        }
        transport.onDataChannelMessage = { [weak self] data in
            guard let self, !self.closed else { return }
            if data == Self.pictureReady {
                self.capture.viewerHasPicture()
            } else if data == Self.requestKeyframe {
                self.capture.requestKeyframe()
            }
        }
        controls.onUserAction = { [weak self] click in
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                self.didAct?(click)
            }
        }
        transport.onInputDataChannelMessage = { [weak self, inputQueue, controls] data, release in
            if data == RemoteInputSource.request {
                inputQueue.enqueueOnMain(release: release) { [weak self] in
                    guard let self, self.connected, !self.closed else { return }
                    if !RemoteInputSource.toggle() { self.sendMessage("input-source-unavailable") }
                }
            } else {
                inputQueue.enqueue(release: release) { controls.handle(data) }
            }
        }
        transport.onMicPacket = { [mic] in mic.receive($0) }
    }

    func notifyDirectionChange() {
        sendMessage("direction-switched")
    }

    @discardableResult
    func sendMessage(_ text: String) -> Bool {
        transport.sendDataChannelText(text)
    }

    func shutdown() {
        closed = true
        prepareTask?.cancel()
        prepareTask = nil
        cursorTask?.cancel()
        cursorTask = nil
        followTask?.cancel()
        transport.onInputDataChannelMessage = nil
        transport.onMicPacket = nil
        mic.close()
        inputQueue.close {
            controls.releaseHeld()
        }
        capture.stop()
        transport.close()
        let stream = capture.detachStream()
        if captureStarted, let stream {
            captureStarted = false
            let capture = self.capture
            Task { @MainActor in
                try? await stream.stopCapture()
                capture.removeOutput(from: stream)
                #if !TAILREMOTE_RELEASE_APP
                capture.trace?.flush()
                #endif
            }
        } else if let stream {
            capture.removeOutput(from: stream)
        }
    }

    private func startCursorPolling() {
        guard cursorTask == nil else { return }
        cursorTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, !self.closed {
                let shape = MediaEngine.currentCursorShape()
                // 刚连上时数据通道还没打开，没发出去的下次再发。
                if shape != self.lastCursorShape, self.sendMessage("{\"type\":\"cursor-shape\",\"cursor\":\"\(shape)\"}") {
                    self.lastCursorShape = shape
                }
                try? await Task.sleep(for: .milliseconds(75))
            }
        }
    }
}
