import AppKit
import CommonCrypto
import Foundation

@MainActor
final class AppUpdater {
    static let shared = AppUpdater()
    var hasActiveSessions: () -> Bool = { false }
    let updatesEnabled: Bool
    static let didChangeNotification = Notification.Name("TailRemoteAppUpdaterDidChange")

    static let manifestURL = URL(string: "https://github.com/ifccod/cc-remote/releases/latest/download/latest.json")!

    enum State: Equatable {
        case idle
        case checking
        case available(UpdateRelease)
        case downloading(version: String, progress: Double)
        case verifying
        case installing
        case error(String)
    }

    var state: State = .idle {
        didSet {
            onStateChanged?(remoteStatusPayload())
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    var onStateChanged: (([String: Any]) -> Void)?
    private(set) var lastAvailableRelease: UpdateRelease?
    private let makeSessionConfiguration: () -> URLSessionConfiguration
    private let executableURLProvider: @Sendable () -> URL?
    private let relaunchExecutable: String
    private let terminate: @MainActor () -> Void
    /// 替换脚本最多等 30 秒。过了这个时间本进程还在，说明退出被取消，更新没有发生。
    var abandonedAfter: TimeInterval = 35
    private let cachedInitialVersion: String?

    init(
        updatesEnabled: Bool = true,
        makeSessionConfiguration: @escaping () -> URLSessionConfiguration = { .ephemeral },
        executableURLProvider: @escaping @Sendable () -> URL? = { InstalledAppBundle.currentProcessExecutableURL() },
        relaunchExecutable: String = "/usr/bin/open",
        terminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }
    ) {
        self.relaunchExecutable = relaunchExecutable
        self.terminate = terminate
        self.makeSessionConfiguration = makeSessionConfiguration
        self.executableURLProvider = executableURLProvider
        self.updatesEnabled = updatesEnabled
        self.cachedInitialVersion = updatesEnabled
            ? InstalledAppBundle.resolve(executableURL: executableURLProvider())?.version
            : Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    func remoteStatusPayload() -> [String: Any] {
        var payload: [String: Any] = ["current": currentVersion]
        switch state {
        case .idle, .checking: payload["state"] = "idle"
        case .available: payload["state"] = "available"
        case .downloading(_, let progress):
            payload["state"] = "downloading"
            payload["progress"] = min(1, max(0, progress))
        case .verifying: payload["state"] = "verifying"
        case .installing: payload["state"] = "installing"
        case .error(let error):
            payload["state"] = "error"
            payload["error"] = error
        }
        if payload["state"] as? String != "idle", let release = lastAvailableRelease {
            payload["available"] = release.version
            if !release.notes.isEmpty { payload["notes"] = release.notes }
        }
        return payload
    }

    @discardableResult
    func installAvailableForRemote() -> Bool {
        guard updatesEnabled else { return false }
        switch state {
        case .downloading, .verifying, .installing: return true
        case .available(let release): install(release: release)
        case .error:
            guard lastAvailableRelease != nil else { return false }
            retryInstall()
        default: return false
        }
        return true
    }

    private var periodicTimer: DispatchSourceTimer?
    private var lastCheckedAt: Date = .distantPast
    private var lastCheckFailed = false
    private var operationID: UInt64 = 0
    private var activeCancel: (() -> Void)?

    private func resolveInstalledApp() -> InstalledAppBundle? {
        InstalledAppBundle.resolve(executableURL: executableURLProvider())
    }

    private func requireInstalledApp() throws -> InstalledAppBundle {
        guard let installed = resolveInstalledApp() else {
            throw NSError(domain: "TailRemoteUpdater", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Automatic updates are only available when running from CC远程.app."
            ])
        }
        return installed
    }

    var currentVersion: String {
        cachedInitialVersion ?? "dev"
    }

    var availableRelease: UpdateRelease? {
        if case .available(let release) = state { return release }
        return nil
    }

    static let automaticChecksKey = "CCRemote.automaticUpdateChecks"
    var automaticChecks: Bool {
        get { UserDefaults.standard.object(forKey: Self.automaticChecksKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.automaticChecksKey)
            if newValue {
                startAutomaticChecks()
            } else {
                periodicTimer?.cancel()
                periodicTimer = nil
            }
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    func startAutomaticChecks() {
        guard updatesEnabled, automaticChecks else { return }
        guard periodicTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .seconds(6), repeating: .seconds(3600), leeway: .seconds(60))
        timer.setEventHandler { [weak self] in self?.checkInBackground() }
        timer.resume()
        periodicTimer = timer
    }

    // 用墙钟计算经过的时间，合盖休眠也计入间隔。失败时允许下一次定时检查重试。
    func backgroundCheckDue(at now: Date) -> Bool {
        let elapsed = now.timeIntervalSince(lastCheckedAt)
        return elapsed < 0 || elapsed >= (lastCheckFailed ? 30 * 60 : 6 * 3600)
    }

    func checkInBackground() {
        guard automaticChecks, backgroundCheckDue(at: Date()) else { return }
        checkForUpdates(manual: false)
    }

    func checkIfStale(minInterval: TimeInterval = 30 * 60) {
        guard automaticChecks, Date().timeIntervalSince(lastCheckedAt) >= minInterval else { return }
        checkForUpdates(manual: false)
    }

    func checkForUpdates(
        manual: Bool,
        showAlerts: Bool = true,
        completion: (@MainActor (String?) -> Void)? = nil
    ) {
        guard updatesEnabled else {
            completion?("Updates are disabled in this build of CC 远程.")
            return
        }
        switch state {
        case .checking, .downloading, .verifying, .installing:
            completion?(nil)
            return
        default:
            break
        }
        guard let installed = resolveInstalledApp() else {
            if manual {
                let message = "Automatic updates are only available when running from CC远程.app."
                state = .idle
                if showAlerts {
                    showErrorAlert(
                        title: AppLanguage.t("update.checkFailedTitle"),
                        summary: AppLanguage.t("ai.updateFailed"),
                        rawError: message,
                        context: "App update check"
                    )
                }
                completion?(message)
                return
            }
            completion?(nil)
            return
        }
        let started = Date()
        lastCheckedAt = started
        if manual {
            state = .checking
        }

        _ = fetchManifest { [weak self] result in
            guard let self, self.lastCheckedAt == started, manual || self.automaticChecks else {
                completion?(nil)
                return
            }
            switch result {
            case .success(let manifest):
                self.lastCheckFailed = false
                switch self.state {
                case .downloading, .verifying, .installing:
                    completion?(nil)
                    return
                case .checking where !manual:
                    completion?(nil)
                    return
                default:
                    break
                }
                guard let release = self.release(from: manifest, installed: installed) else {
                    self.lastAvailableRelease = nil
                    self.state = .idle
                    if manual && showAlerts {
                        self.showInfoAlert(
                            title: AppLanguage.t("update.upToDateTitle"),
                            body: AppLanguage.t("update.upToDateBody", ["version": installed.version])
                        )
                    }
                    completion?(nil)
                    return
                }

                let skipped = SettingsStore.loadSkippedUpdateVersion()
                if !manual && skipped == release.version {
                    self.state = .idle
                    completion?(nil)
                    return
                }

                self.lastAvailableRelease = release
                self.state = .available(release)
                if showAlerts && (manual || !self.hasActiveSessions()) { self.presentAvailableUpdate(release) }
                completion?(nil)
            case .failure(let error):
                self.lastCheckFailed = true
                if manual {
                    if case .checking = self.state {
                        self.state = .idle
                    }
                    if showAlerts {
                        self.showErrorAlert(
                            title: AppLanguage.t("update.checkFailedTitle"),
                            summary: AppLanguage.t("ai.updateFailed"),
                            rawError: error.localizedDescription,
                            context: "App update check"
                        )
                    }
                } else {
                    NSLog("TailRemote update check: %@", error.localizedDescription)
                }
                completion?(error.localizedDescription)
            }
        }
    }

    func dismissForNow() {
        if case .error = state {
            state = .idle
        }
    }

    func skipVersion(_ version: String) {
        SettingsStore.saveSkippedUpdateVersion(version)
        state = .idle
    }

    private func cancelActiveOperation() -> UInt64 {
        operationID &+= 1
        let cancel = activeCancel
        activeCancel = nil
        cancel?()
        return operationID
    }

    func retryInstall() {
        guard updatesEnabled else { return }
        switch state {
        case .checking, .downloading, .verifying, .installing:
            return
        default:
            break
        }
        let opID = cancelActiveOperation()
        guard let installed = resolveInstalledApp() else {
            state = .error("Automatic updates are only available when running from CC远程.app.")
            return
        }
        lastCheckedAt = Date()
        state = .checking
        let task = fetchManifest { [weak self] result in
            guard let self, self.operationID == opID else { return }
            self.activeCancel = nil
            switch result {
            case .success(let manifest):
                guard let release = self.release(from: manifest, installed: installed) else {
                    self.lastAvailableRelease = nil
                    self.state = .idle
                    return
                }
                self.install(release: release)
            case .failure(let error):
                if let urlError = error as? URLError, urlError.code == .cancelled { return }
                self.state = .error(error.localizedDescription)
                NSLog("TailRemote update retry failed: %@", error.localizedDescription)
            }
        }
        activeCancel = { task.cancel() }
    }

    @inline(never)
    private func release(from manifest: UpdateManifest, installed: InstalledAppBundle) -> UpdateRelease? {
        guard let asset = manifest.assetForCurrentMac(),
              let version = asset.version ?? manifest.version,
              SemVer.isNewer(version, than: installed.version) else {
            return nil
        }
        // 较早的系统 tar 未必支持 ARM64 过滤器，继续使用 ZIP。
        let preferXZ: Bool
        if #available(macOS 14.8, *) { preferXZ = true } else { preferXZ = false }
        return asset.release(version: version, notes: manifest.localizedNotes(for: AppLanguage.shared.resolvedCode), preferXZ: preferXZ)
    }

    func install(release: UpdateRelease) {
        guard updatesEnabled else { return }
        let opID = cancelActiveOperation()
        lastAvailableRelease = release
        let target: InstalledAppBundle
        do {
            target = try requireInstalledApp()
            guard SemVer.isNewer(release.version, than: target.version) else {
                throw NSError(domain: "TailRemoteUpdater", code: 11, userInfo: [
                    NSLocalizedDescriptionKey: "Update version \(release.version) is not newer than installed version \(target.version)."
                ])
            }
            try Self.checkInstallWritable(for: target)
        } catch {
            state = .error(error.localizedDescription)
            NSLog("TailRemote update install rejected: %@", error.localizedDescription)
            return
        }
        state = .downloading(version: release.version, progress: 0)
        downloadWithFallback(
            urls: release.urls,
            index: 0,
            lastError: nil,
            opID: opID,
            onProgress: { [weak self] progress in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.operationID == opID, case .downloading = self.state else { return }
                    self.state = .downloading(version: release.version, progress: progress)
                }
            },
            completion: { [weak self] result in
                guard let self else {
                    if case .success(let zipURL) = result { try? FileManager.default.removeItem(at: zipURL) }
                    return
                }
                guard self.operationID == opID else {
                    if case .success(let zipURL) = result { try? FileManager.default.removeItem(at: zipURL) }
                    return
                }
                self.activeCancel = nil
                switch result {
                case .failure(let error):
                    if let urlError = error as? URLError, urlError.code == .cancelled {
                        self.state = .available(release)
                    } else {
                        self.state = .error(error.localizedDescription)
                        NSLog("TailRemote update install failed: %@", error.localizedDescription)
                    }
                case .success(let zipURL):
                    self.state = .verifying
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        let stagedResult = Result {
                            try Self.verifyAndStageUpdate(zipURL: zipURL, expectedHex: release.digest(for: zipURL), installedApp: target, expectedVersion: release.version)
                        }
                        try? FileManager.default.removeItem(at: zipURL)
                        DispatchQueue.main.async { [weak self] in
                            guard let self else {
                                if case .success(let staged) = stagedResult { try? FileManager.default.removeItem(at: staged.stageDir) }
                                return
                            }
                            guard self.operationID == opID else {
                                if case .success(let staged) = stagedResult { try? FileManager.default.removeItem(at: staged.stageDir) }
                                return
                            }
                            switch stagedResult {
                            case .failure(let error):
                                if let fallback = release.zipFallback(after: error, file: zipURL) {
                                    NSLog("TailRemote XZ update could not be extracted; retrying with ZIP")
                                    self.install(release: fallback)
                                    return
                                }
                                self.state = .error(error.localizedDescription)
                                NSLog("TailRemote update install failed: %@", error.localizedDescription)
                            case .success(let staged):
                                do {
                                    let liveTarget = try self.requireInstalledApp()
                                    guard liveTarget.bundleURL == target.bundleURL else {
                                        throw NSError(domain: "TailRemoteUpdater", code: 12, userInfo: [
                                            NSLocalizedDescriptionKey: "Installed CC远程.app location changed during update verification."
                                        ])
                                    }
                                    try Self.checkInstallWritable(for: liveTarget)
                                    self.state = .installing
                                    self.handOffAndSwap(staged: staged, target: liveTarget)
                                } catch {
                                    try? FileManager.default.removeItem(at: staged.stageDir)
                                    self.state = .error(error.localizedDescription)
                                    NSLog("TailRemote update install failed: %@", error.localizedDescription)
                                }
                            }
                        }
                    }
                }
            }
        )
    }

    /// 先把配对密钥交给新版，再替换应用。交接失败不影响更新；没换成时把密钥写回，让本版本继续可读。
    /// 真正替换发生在本进程退出之后，那时失败、崩溃或断电都来不及写回：重新打开的旧版会弹一次钥匙串授权，
    /// 数据还在，读取失败也不会新建身份（见 PairingStore.load）。
    private func handOffAndSwap(staged: (stageDir: URL, extractedApp: URL), target: InstalledAppBundle) {
        KeychainHandoff.setFrozen(true)
        DispatchQueue.global(qos: .userInitiated).async {
            // 跳过损坏的旧记录，否则一条坏数据会让其余条目每次更新都弹窗。
            let items = KeychainHandoff.readItems().filter(KeychainHandoff.isValid)
            let handedOff = KeychainHandoff.send(items, to: staged.extractedApp)
            // 超时或中途失败时，新版可能已经写了一部分。
            if !handedOff { _ = KeychainHandoff.overwrite(items) }
            DispatchQueue.main.async {
                @MainActor func abandon(_ message: String) {
                    _ = KeychainHandoff.overwrite(items)
                    KeychainHandoff.setFrozen(false)
                    self.state = .error(message)
                    NSLog("TailRemote update install failed: %@", message)
                }
                do {
                    try Self.launchSwapHelper(
                        newAppURL: staged.extractedApp, targetAppURL: target.bundleURL,
                        stageDir: staged.stageDir, relaunchExecutable: self.relaunchExecutable
                    )
                } catch {
                    try? FileManager.default.removeItem(at: staged.stageDir)
                    abandon(error.localizedDescription)
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { self.terminate() }
                DispatchQueue.main.asyncAfter(deadline: .now() + self.abandonedAfter) {
                    abandon("应用没有退出，更新未完成，请重试。")
                }
            }
        }
    }

    // MARK: - Alerts

    /// 说明再长也只在限高的区域里滚动，不能把按钮挤出屏幕。
    static func availableAlert(_ release: UpdateRelease) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = AppLanguage.t("update.availableTitle", ["version": release.version])
        alert.informativeText = "更新将重启应用并断开当前连接。"
        if !release.notes.isEmpty {
            let scroll = NSTextView.scrollableTextView()
            scroll.frame = NSRect(x: 0, y: 0, width: 360, height: 220)
            scroll.drawsBackground = false
            if let text = scroll.documentView as? NSTextView {
                text.isEditable = false
                text.drawsBackground = false
                text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                text.textColor = .labelColor
                text.string = release.notes.replacingOccurrences(of: "**", with: "")
                if let container = text.textContainer, let layout = text.layoutManager {
                    layout.ensureLayout(for: container)
                    scroll.frame.size.height = min(220, ceil(layout.usedRect(for: container).height) + 4)
                }
            }
            alert.accessoryView = scroll
        }
        alert.addButton(withTitle: AppLanguage.t("update.now")).keyEquivalent = ""
        alert.addButton(withTitle: AppLanguage.t("update.later")).keyEquivalent = "\r"
        return alert
    }

    @inline(never)
    func presentAvailableUpdate(_ release: UpdateRelease) {
        guard updatesEnabled else { return }
        let alert = Self.availableAlert(release)
        NonModalAlert.present(alert, tag: "update-available", onResponse: { [weak self] response in
            guard response == .alertFirstButtonReturn, let self,
                  case .available(let current) = self.state, current == release else { return }
            self.install(release: current)
        })
    }

    @inline(never)
    private func showInfoAlert(title: String, body: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = body
        let okButton = alert.addButton(withTitle: AppLanguage.t("update.ok"))
        okButton.keyEquivalent = "\r"
        NonModalAlert.present(alert, tag: "update-info")
    }

    @inline(never)
    private func showErrorAlert(title: String, summary: String, rawError: String, context: String) {
        NonModalAlert.presentError(
            tag: "update-error",
            title: title,
            summary: summary,
            context: context,
            rawError: rawError,
            status: "currentVersion=\(currentVersion), manifestURL=\(Self.manifestURL.absoluteString)"
        )
    }
}

extension AppUpdater {

    // MARK: - Networking & Verification

    private func fetchManifest(
        completion: @escaping @MainActor (Result<UpdateManifest, Error>) -> Void
    ) -> URLSessionDataTask {
        let config = makeSessionConfiguration()
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        var request = URLRequest(url: Self.manifestURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let task = session.dataTask(with: request) { data, response, error in
            let result: Result<UpdateManifest, Error>
            if let error {
                result = .failure(error)
            } else if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), let data {
                result = Result { try UpdateManifest(data: data) }
            } else {
                result = .failure(NSError(domain: "TailRemoteUpdater", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Update server returned an unexpected response."
                ]))
            }
            DispatchQueue.main.async {
                completion(result)
            }
        }
        task.resume()
        session.finishTasksAndInvalidate()
        return task
    }

    private func downloadWithFallback(
        urls: [URL],
        index: Int,
        lastError: Error?,
        opID: UInt64,
        onProgress: @escaping @Sendable (Double) -> Void,
        completion: @escaping @MainActor (Result<URL, Error>) -> Void
    ) {
        guard operationID == opID else {
            completion(.failure(URLError(.cancelled)))
            return
        }
        guard index < urls.count else {
            let err = lastError ?? NSError(domain: "TailRemoteUpdater", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "No download URL available."
            ])
            completion(.failure(err))
            return
        }
        let url = urls[index]
        let task = downloadSingle(url: url, onProgress: onProgress) { [weak self] result in
            guard let self else {
                if case .success(let dest) = result { try? FileManager.default.removeItem(at: dest) }
                return
            }
            switch result {
            case .success(let dest):
                completion(.success(dest))
            case .failure(let error):
                if let urlError = error as? URLError, urlError.code == .cancelled {
                    completion(.failure(urlError))
                    return
                }
                NSLog("TailRemote updater: download failed from %@ (%@), trying fallback…",
                      url.absoluteString, error.localizedDescription)
                self.downloadWithFallback(
                    urls: urls,
                    index: index + 1,
                    lastError: error,
                    opID: opID,
                    onProgress: onProgress,
                    completion: completion
                )
            }
        }
        activeCancel = { task.cancel() }
    }

    private func downloadSingle(
        url: URL,
        onProgress: @escaping @Sendable (Double) -> Void,
        completion: @escaping @MainActor (Result<URL, Error>) -> Void
    ) -> URLSessionDownloadTask {
        final class ProgressState: @unchecked Sendable {
            let lock = NSLock()
            var lastReport = Date.distantPast
            var observation: NSKeyValueObservation?
        }

        let config = makeSessionConfiguration()
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 300
        let state = ProgressState()
        let session = URLSession(configuration: config)
        let task = session.downloadTask(with: url) { location, response, error in
            state.lock.withLock {
                state.observation?.invalidate()
                state.observation = nil
            }
            let result: Result<URL, Error>
            if let error {
                result = .failure(error)
            } else if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                result = .failure(NSError(domain: "TailRemoteUpdater", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "Download failed with HTTP status \(http.statusCode)."
                ]))
            } else if let location {
                let ext = url.lastPathComponent.hasSuffix(".tar.xz") ? "tar.xz" : "zip"
                let dest = FileManager.default.temporaryDirectory
                    .appendingPathComponent("TailRemote-download-\(UUID().uuidString).\(ext)")
                do {
                    try FileManager.default.moveItem(at: location, to: dest)
                    onProgress(1.0)
                    result = .success(dest)
                } catch {
                    result = .failure(error)
                }
            } else {
                result = .failure(NSError(domain: "TailRemoteUpdater", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "Download did not produce a file."
                ]))
            }
            DispatchQueue.main.async {
                completion(result)
            }
        }
        let obs = task.progress.observe(\.fractionCompleted) { progress, _ in
            guard progress.totalUnitCount > 0 else { return }
            let now = Date()
            let shouldReport = state.lock.withLock { () -> Bool in
                guard now.timeIntervalSince(state.lastReport) >= 0.12 else { return false }
                state.lastReport = now
                return true
            }
            if shouldReport {
                onProgress(min(1.0, progress.fractionCompleted))
            }
        }
        state.lock.withLock { state.observation = obs }
        task.resume()
        session.finishTasksAndInvalidate()
        return task
    }

    @inline(never)
    nonisolated static func verifyAndStageUpdate(
        zipURL: URL, expectedHex: String, installedApp: InstalledAppBundle, expectedVersion: String? = nil
    ) throws -> (stageDir: URL, extractedApp: URL) {
        try verifySHA256(fileURL: zipURL, expectedHex: expectedHex)
        let stageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TailRemote-Update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        do {
            let extractedApp = try extractAndVerifyApp(zipURL: zipURL, into: stageDir, installedApp: installedApp)
            if let expectedVersion, InstalledAppBundle.validate(appBundleURL: extractedApp)?.version != expectedVersion {
                throw CocoaError(.fileReadCorruptFile)
            }
            return (stageDir, extractedApp)
        } catch {
            try? FileManager.default.removeItem(at: stageDir)
            throw error
        }
    }

    private nonisolated static func verifySHA256(fileURL: URL, expectedHex: String) throws {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var ctx = CC_SHA256_CTX()
        CC_SHA256_Init(&ctx)
        while autoreleasepool(invoking: {
            let chunk = (try? handle.read(upToCount: 256 * 1024)) ?? Data()
            if chunk.isEmpty { return false }
            chunk.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    _ = CC_SHA256_Update(&ctx, base, CC_LONG(ptr.count))
                }
            }
            return true
        }) {}
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&digest, &ctx)
        let actual = digest.map { String(format: "%02x", $0) }.joined()
        guard actual.caseInsensitiveCompare(expectedHex) == .orderedSame else {
            throw NSError(domain: "TailRemoteUpdater", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Downloaded update failed SHA-256 integrity check."
            ])
        }
    }

    private nonisolated static func extractAndVerifyApp(
        zipURL: URL, into stageDir: URL, installedApp: InstalledAppBundle
    ) throws -> URL {
        let unzip = Process()
        if zipURL.lastPathComponent.hasSuffix(".tar.xz") {
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            unzip.arguments = ["-xJf", zipURL.path, "-C", stageDir.path]
        } else {
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-xk", zipURL.path, stageDir.path]
        }
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else {
            throw NSError(domain: "TailRemoteUpdater", code: UpdateRelease.extractFailedCode, userInfo: [
                NSLocalizedDescriptionKey: "Could not extract update archive."
            ])
        }

        let items = try FileManager.default.contentsOfDirectory(at: stageDir, includingPropertiesForKeys: nil)
        guard let newApp = items.first(where: { $0.pathExtension == "app" }) else {
            throw NSError(domain: "TailRemoteUpdater", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Update archive did not contain CC远程.app."
            ])
        }
        guard let stagedBundle = InstalledAppBundle.validate(appBundleURL: newApp) else {
            throw NSError(domain: "TailRemoteUpdater", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Update archive did not contain a valid CC远程.app bundle."
            ])
        }
        guard SemVer.isNewer(stagedBundle.version, than: installedApp.version) else {
            throw NSError(domain: "TailRemoteUpdater", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Update archive version \(stagedBundle.version) is not newer than installed version \(installedApp.version)."
            ])
        }

        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = ["--verify", "--deep", "--strict", newApp.path]
        try verify.run()
        verify.waitUntilExit()
        guard verify.terminationStatus == 0 else {
            throw NSError(domain: "TailRemoteUpdater", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "Update package failed macOS code signature verification."
            ])
        }

        // 临时签名没有可继承的身份。自签名应用必须逐字节匹配已安装版本的签名证书。
        guard let signer = signingCertificate(installedApp.bundleURL),
              signer == signingCertificate(newApp), stagedBundle.executableName == installedApp.executableName else {
            throw NSError(domain: "LanRemoteUpdater", code: 8, userInfo: [
                NSLocalizedDescriptionKey: "更新签名与已安装版本不一致，请从项目发布页核实安装包。"
            ])
        }
        // If the running app has a real Apple Team ID, require the downloaded update to match it.
        if let currentTeam = codeSigningTeamID(for: installedApp.bundleURL), !currentTeam.isEmpty {
            let nextTeam = codeSigningTeamID(for: newApp)
            guard nextTeam == currentTeam else {
                throw NSError(domain: "TailRemoteUpdater", code: 8, userInfo: [
                    NSLocalizedDescriptionKey: "Update signature Team ID does not match the installed app."
                ])
            }
        }
        return newApp
    }

    private nonisolated static func signingCertificate(_ url: URL) -> Data? {
        var code: SecStaticCode?, info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let certificates = (info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first else { return nil }
        return SecCertificateCopyData(leaf) as Data
    }

    private nonisolated static func codeSigningTeamID(for appURL: URL) -> String? {
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["-dv", "--verbose=2", appURL.path]
        proc.standardError = pipe
        proc.standardOutput = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""
            for line in output.split(separator: "\n") {
                if line.hasPrefix("TeamIdentifier=") {
                    let value = line.dropFirst("TeamIdentifier=".count).trimmingCharacters(in: .whitespaces)
                    return value == "not set" ? nil : value
                }
            }
        } catch {}
        return nil
    }

    private nonisolated static func checkInstallWritable(for target: InstalledAppBundle) throws {
        let targetApp = target.bundleURL
        let parentDir = targetApp.deletingLastPathComponent()
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: parentDir.path) && fm.isWritableFile(atPath: targetApp.path) else {
            throw NSError(domain: "TailRemoteUpdater", code: 9, userInfo: [
                NSLocalizedDescriptionKey: "Cannot update \(targetApp.lastPathComponent) in \(parentDir.path) without write permission. Move CC远程.app to ~/Applications or install the update manually."
            ])
        }
    }

    @discardableResult
    nonisolated static func launchSwapHelper(
        newAppURL: URL,
        targetAppURL: URL,
        stageDir: URL,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        relaunchExecutable: String = "/usr/bin/open"
    ) throws -> Process {
        let script = """
        PID="$1";NEW_APP="$2";TARGET_APP="$3";STAGE_DIR="$4";RELAUNCH_BIN="$5"
        cleanup_stage(){
        case "$STAGE_DIR" in /*)
        base=$(/usr/bin/basename -- "$STAGE_DIR" 2>/dev/null || true)
        case "$base" in TailRemote-Update-*)
        [ "$STAGE_DIR" != "/" ] && [ "$STAGE_DIR" != "$TARGET_APP" ] && [ -d "$STAGE_DIR" ] && [ ! -L "$STAGE_DIR" ] && /bin/rm -rf -- "$STAGE_DIR" 2>/dev/null || true
        ;;esac;;esac
        }
        validate_app(){
        app="$1"
        case "$app" in /*.app);;*)return 1;;esac
        base=$(/usr/bin/basename -- "$app" 2>/dev/null || true)
        [ "$base" != ".app" ] || return 1
        [ -d "$app" ] && [ ! -L "$app" ] || return 1
        [ -d "$app/Contents" ] && [ ! -L "$app/Contents" ] || return 1
        [ -d "$app/Contents/MacOS" ] && [ ! -L "$app/Contents/MacOS" ] || return 1
        plist="$app/Contents/Info.plist"
        [ -f "$plist" ] && [ ! -L "$plist" ] || return 1
        bid=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$plist" 2>/dev/null) || return 1
        [ "$bid" = "\(InstalledAppBundle.expectedBundleIdentifier)" ] || return 1
        ptype=$(/usr/libexec/PlistBuddy -c "Print :CFBundlePackageType" "$plist" 2>/dev/null) || return 1
        [ "$ptype" = "APPL" ] || return 1
        exec_name=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$plist" 2>/dev/null) || return 1
        case "$exec_name" in ""|"."|".."|*/*)return 1;;esac
        [ -f "$app/Contents/MacOS/$exec_name" ] && [ ! -L "$app/Contents/MacOS/$exec_name" ] || return 1
        return 0
        }
        case "$PID" in ""|*[!0-9]*)cleanup_stage;exit 1;;esac
        [ "$PID" -le 0 ] 2>/dev/null && { cleanup_stage;exit 1; }
        wait_ticks=0
        while /bin/kill -0 "$PID" 2>/dev/null; do
        wait_ticks=$((wait_ticks + 1))
        [ "$wait_ticks" -ge 150 ] && { cleanup_stage;exit 1; }
        /bin/sleep 0.2
        done
        if ! validate_app "$TARGET_APP" || ! validate_app "$NEW_APP"; then cleanup_stage;exit 1; fi
        STAGED_NEXT="${TARGET_APP%.app}.new-$$-$(/usr/bin/uuidgen).app"
        BACKUP="${TARGET_APP}.backup-$$-$(/usr/bin/uuidgen)"
        if [ ! -e "$STAGED_NEXT" ] && [ ! -L "$STAGED_NEXT" ] && [ ! -e "$BACKUP" ] && [ ! -L "$BACKUP" ]; then
        if /usr/bin/ditto "$NEW_APP" "$STAGED_NEXT" 2>/dev/null && validate_app "$STAGED_NEXT"; then
        if /bin/mv -- "$TARGET_APP" "$BACKUP" 2>/dev/null; then
        if [ ! -e "$TARGET_APP" ] && [ ! -L "$TARGET_APP" ] && /bin/mv -- "$STAGED_NEXT" "$TARGET_APP" 2>/dev/null; then
        if "$RELAUNCH_BIN" "$TARGET_APP"; then /bin/rm -rf -- "$BACKUP";cleanup_stage;exit 0; fi
        /bin/rm -rf -- "$TARGET_APP"
        fi
        [ ! -e "$TARGET_APP" ] && [ ! -L "$TARGET_APP" ] && /bin/mv -- "$BACKUP" "$TARGET_APP" 2>/dev/null || true
        fi
        fi
        /bin/rm -rf -- "$STAGED_NEXT" 2>/dev/null || true
        fi
        "$RELAUNCH_BIN" "$TARGET_APP" 2>/dev/null || true
        cleanup_stage
        exit 1
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c", script, "tailremote-updater",
            String(pid), newAppURL.path, targetAppURL.path, stageDir.path, relaunchExecutable
        ]
        try proc.run()
        return proc
    }
}
