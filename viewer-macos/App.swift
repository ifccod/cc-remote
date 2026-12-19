import AppKit
import VideoToolbox

#if !LOOPBACK_TEST && !CC_UNIFIED
@main
#endif
@MainActor public final class Viewer: NSObject {
    #if !CC_UNIFIED
    public static func main() {
        let app = NSApplication.shared
        if CommandLine.arguments.contains("--check") {
            checkLayout()
            print("LanRemote Viewer 窗口检查通过")
            return
        }
        let delegate = Viewer()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    #endif
    private var sessions = [SessionWindow]()
    public override init() { super.init() }

    public func open(_ text: String) {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let link = try? Endpoint(raw, code: ""), let existing = sessions.first(where: { $0.matches(link.origin) }) {
            existing.window.makeKeyAndOrderFront(nil)
            return
        }
        let session = create()
        session.show(tabOf: nil)
        session.prefill(raw)
    }

    #if !CC_UNIFIED

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let appMenu = NSMenu()
        #if !LOOPBACK_TEST && !CC_UNIFIED
        appMenu.addItem(withTitle: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: "").target = self
        AppUpdater.shared.hasActiveSessions = { [weak self] in self?.isConnected == true }
        AppUpdater.shared.startAutomaticChecks()
        AppUpdater.shared.onStateChanged = { state in
            if state["state"] as? String == "error", let error = state["error"] as? String {
                let alert = NSAlert()
                alert.messageText = "更新失败"
                alert.informativeText = error
                alert.addButton(withTitle: "好")
                NonModalAlert.present(alert, tag: "update-error")
            }
        }
        #endif
        appMenu.addItem(withTitle: "退出 LanRemote Viewer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(withTitle: "LanRemote Viewer", action: nil, keyEquivalent: "").submenu = appMenu
        installMenus(menu)
        NSApp.mainMenu = menu
        newWindow()
        NSApp.activate(ignoringOtherApps: true)
    }
    #endif

    public func installMenus(_ menu: NSMenu) {
        let file = NSMenu(title: "连接")
        file.addItem(withTitle: "新建窗口", action: #selector(newWindow), keyEquivalent: "n").target = self
        file.addItem(withTitle: "新建标签页", action: #selector(newTab), keyEquivalent: "t").target = self
        file.addItem(withTitle: "关闭当前连接窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(withTitle: "连接", action: nil, keyEquivalent: "").submenu = file
        let edit = NSMenu(title: "编辑")
        for (name, action, key) in [("剪切", #selector(NSText.cut(_:)), "x"), ("复制", #selector(NSText.copy(_:)), "c"), ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(withTitle: name, action: action, keyEquivalent: key)
        }
        menu.addItem(withTitle: "编辑", action: nil, keyEquivalent: "").submenu = edit
        let windows = NSMenu(title: "窗口")
        windows.addItem(withTitle: "合并所有窗口", action: #selector(NSWindow.mergeAllWindows(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "窗口", action: nil, keyEquivalent: "").submenu = windows
        NSApp.windowsMenu = windows
    }

    #if !LOOPBACK_TEST && !CC_UNIFIED
    @objc private func checkForUpdates() { AppUpdater.shared.checkForUpdates(manual: true) }
    #endif
    @objc func newWindow() { open("") }
    @objc func newTab() {
        let parent = sessions.first { $0.window.isKeyWindow }?.window
        create().show(tabOf: parent)
    }

    private func create() -> SessionWindow {
        let session = SessionWindow()
        sessions.append(session)
        session.setupWindow(owner: self)
        return session
    }
    func closed(_ session: SessionWindow) { sessions.removeAll { $0 === session } }
    public func releaseFocus() { sessions.forEach { $0.releaseFocus() } }
    public func disconnectAll() { sessions.forEach { $0.disconnect() } }
    public var isConnected: Bool { sessions.contains { $0.connectedToHost } }
    #if !CC_UNIFIED
    public func applicationDidResignActive(_ notification: Notification) { releaseFocus() }
    public func applicationWillTerminate(_ notification: Notification) { sessions.forEach { $0.disconnect() } }
    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    #endif

    public static func checkLayout() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let app = Viewer()
        let first = app.create(), second = app.create()
        first.checkLayout()
        second.checkLayout()
        precondition(first.window !== second.window && app.sessions.count == 2)
        first.window.close()
        precondition(app.sessions.count == 1 && app.sessions.first === second)
        second.window.close()
        precondition(app.sessions.isEmpty)
    }
}

#if !CC_UNIFIED
extension Viewer: NSApplicationDelegate {}
#endif

@MainActor final class SessionWindow: NSObject, NSWindowDelegate {
    private weak var owner: Viewer?
    private var retirement: Task<Void, Never>?
    private let bitrate = NSPopUpButton()
    private let caps = [0, 3, 5, 10, 15, 25, 35, 50]
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 660), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    private let desktop = Desktop(frame: .zero)
    private let form = NSStackView()
    private let bar = NSStackView()
    private let address = NSTextField(), code = NSSecureTextField()
    private let display = NSPopUpButton(), quality = NSPopUpButton(), fps = NSPopUpButton(), codec = NSPopUpButton()
    private let sound = NSButton(checkboxWithTitle: "播放主机声音", target: nil, action: nil)
    private let systemKeys = NSButton(checkboxWithTitle: "接管系统快捷键（需辅助功能权限）", target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: "粘贴主机完整链接。Tailscale HTTPS 无需口令，直连 IP 需要口令。")
    private let state = NSTextField(labelWithString: "本机控制")
    private let stats = NSTextField(labelWithString: "等待首帧…")
    private lazy var connect = NSButton(title: "读取显示器", target: self, action: #selector(begin))
    private lazy var cancel = NSButton(title: "取消", target: self, action: #selector(disconnect))
    private var api: HostAPI?
    private var host: Host?
    private var receiver: Receiver?
    private var sessionID: String?
    private var task: Task<Void, Never>?
    private var resize: Timer?, watchdog: Timer?, counter: Timer?
    private var lastSample: TimeInterval = 0
    private var smartSize: CGSize?
    private var smart: Bool { host?.platform == "macos" && display.indexOfSelectedItem == host?.displays.count }

    var connectedToHost: Bool { receiver != nil }
    func matches(_ origin: URL) -> Bool { connectedToHost && origin.absoluteString == address.stringValue }
    func prefill(_ raw: String) {
        guard !raw.isEmpty else { return }
        address.stringValue = raw
        if let link = try? Endpoint(raw, code: ""), !link.token.isEmpty || link.origin.scheme == "https" { begin() }
        else { window.makeFirstResponder(code) }
    }

    func show(tabOf parent: NSWindow?) {
        window.makeFirstResponder(address)
        if let parent { parent.addTabbedWindow(window, ordered: .above) }
        else { _ = window.cascadeTopLeft(from: NSApp.keyWindow.map { NSPoint(x: $0.frame.minX, y: $0.frame.maxY) } ?? .zero) }
        window.makeKeyAndOrderFront(nil)
    }

    func checkLayout() {
        let viewer = self
        let root = viewer.window.contentView!
        root.layoutSubtreeIfNeeded()
        precondition(root.bounds.contains(viewer.form.frame) && viewer.form.frame.width > 400 && viewer.form.frame.height > 200)
        viewer.form.isHidden = true
        viewer.desktop.isHidden = false
        viewer.state.stringValue = "远程控制 · 系统快捷键"
        viewer.stats.stringValue = "H.265 · 2560×1440 · 120 fps"
        viewer.window.setContentSize(viewer.window.contentMinSize)
        root.layoutSubtreeIfNeeded()
        precondition(viewer.desktop.bounds.contains(viewer.bar.frame) && viewer.bar.frame.width > 300)
    }

    func setupWindow(owner: Viewer) {
        self.owner = owner
        window.tabbingIdentifier = "LanRemoteViewer"
        window.tabbingMode = .automatic
        window.title = "CC 远程 · 新建连接"
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentMinSize = NSSize(width: 760, height: 500)
        window.collectionBehavior = [.fullScreenPrimary]
        window.acceptsMouseMovedEvents = true
        window.center()
        let root = window.contentView!
        desktop.frame = root.bounds
        desktop.autoresizingMask = [.width, .height]
        desktop.isHidden = true
        root.addSubview(desktop)
        root.addSubview(form)
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 15
        form.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: "连接远程桌面")
        title.font = .systemFont(ofSize: 26, weight: .semibold)
        form.addArrangedSubview(title)
        address.placeholderString = "粘贴完整链接，或输入 IP 地址和端口"
        code.placeholderString = "访问口令"
        address.widthAnchor.constraint(equalToConstant: 374).isActive = true
        code.widthAnchor.constraint(equalToConstant: 118).isActive = true
        form.addArrangedSubview(NSStackView(views: [address, code]))
        display.addItem(withTitle: "连接后选择显示器")
        display.widthAnchor.constraint(equalToConstant: 400).isActive = true
        display.isEnabled = false
        form.addArrangedSubview(NSStackView(views: [NSTextField(labelWithString: "远程显示器"), display]))
        quality.addItems(withTitles: ["原始", "均衡", "极速"])
        quality.selectItem(at: 1)
        fps.addItems(withTitles: ["自动帧率", "30 fps", "60 fps", "90 fps", "120 fps"])
        codec.addItems(withTitles: ["自动编码", "H.265", "H.264"])
        form.addArrangedSubview(NSStackView(views: [NSTextField(labelWithString: "串流画质"), quality, fps, codec]))
        bitrate.addItems(withTitles: caps.map { $0 == 0 ? "默认码率" : "\($0) Mbps" })
        form.addArrangedSubview(NSStackView(views: [NSTextField(labelWithString: "码率上限"), bitrate]))
        sound.state = .on
        systemKeys.target = self
        systemKeys.action = #selector(permission)
        form.addArrangedSubview(NSStackView(views: [sound, systemKeys]))
        let help = NSTextField(labelWithString: "鼠标移出画面回到本机。移到顶部显示工具栏，⌃⌥Esc 可紧急释放。")
        help.textColor = .secondaryLabelColor
        form.addArrangedSubview(help)
        connect.keyEquivalent = "\r"
        cancel.isHidden = true
        form.addArrangedSubview(NSStackView(views: [connect, cancel]))
        status.preferredMaxLayoutWidth = 495
        status.maximumNumberOfLines = 3
        form.addArrangedSubview(status)
        desktop.addSubview(bar)
        desktop.toolbar = bar
        bar.orientation = .horizontal
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.appearance = NSAppearance(named: .darkAqua)
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(white: 0.13, alpha: 0.95).cgColor
        bar.layer?.cornerRadius = 12
        bar.edgeInsets = NSEdgeInsets(top: 7, left: 9, bottom: 7, right: 9)
        bar.spacing = 4
        for label in [state, stats] { label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium); bar.addArrangedSubview(label) }
        for (title, action) in [("释放", #selector(releaseKeys)), ("设置", #selector(settings)), ("刷新", #selector(refresh)), ("＋", #selector(addTab)), ("裁剪铺满", #selector(toggleFit(_:))), ("全屏", #selector(fullScreen)), ("断开", #selector(disconnect))] {
            bar.addArrangedSubview(NSButton(title: title, target: self, action: action))
        }
        NSLayoutConstraint.activate([form.centerXAnchor.constraint(equalTo: root.centerXAnchor), form.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            bar.centerXAnchor.constraint(equalTo: desktop.centerXAnchor), bar.topAnchor.constraint(equalTo: desktop.topAnchor, constant: 9)])
        desktop.captureChanged = { [weak self] text in
            self?.state.stringValue = text
            if text.hasPrefix("本机") { self?.bar.isHidden = false }
        }
    }

    @objc private func refresh() {
        guard receiver?.ready == true, window.attachedSheet == nil else { return }
        task?.cancel()
        stopStream(keepPause: true)
        connect.isEnabled = true
        begin()
    }

    @objc private func settings() {
        guard let peer = receiver, peer.ready, window.attachedSheet == nil else { return }
        resize?.invalidate()
        desktop.releaseControl()
        let alert = NSAlert()
        alert.messageText = "连接设置"
        alert.informativeText = "应用后只重连当前桌面。智能适配会创建或调整主机虚拟屏。"
        let originals = [display, quality, fps, bitrate, codec]
        let choices = originals.map { original -> NSPopUpButton in
            let copy = NSPopUpButton()
            copy.addItems(withTitles: original.itemTitles)
            copy.selectItem(at: original.indexOfSelectedItem)
            return copy
        }
        let audio = NSButton(checkboxWithTitle: sound.title, target: nil, action: nil)
        audio.state = sound.state
        let keys = NSButton(checkboxWithTitle: systemKeys.title, target: nil, action: nil)
        keys.state = systemKeys.state
        var rows: [[NSView]] = zip(["显示器", "画质", "帧率", "码率上限", "编码"], choices).map {
            [NSTextField(labelWithString: $0.0), $0.1]
        }
        rows += [[NSView(), audio], [NSView(), keys]]
        let grid = NSGridView(views: rows)
        grid.column(at: 1).width = 310
        grid.rowSpacing = 9
        grid.frame.size = grid.fittingSize
        alert.accessoryView = grid
        alert.addButton(withTitle: "应用并刷新")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self, weak peer] result in
            guard let self, let peer, self.receiver === peer, peer.ready else { return }
            guard result == .alertFirstButtonReturn,
                  audio.state != self.sound.state || keys.state != self.systemKeys.state ||
                  zip(originals, choices).contains(where: { $0.0.indexOfSelectedItem != $0.1.indexOfSelectedItem })
            else { self.scheduleResize(); return }
            for (original, choice) in zip(originals, choices) { original.selectItem(at: choice.indexOfSelectedItem) }
            self.sound.state = audio.state
            let requestPermission = keys.state == .on && self.systemKeys.state != .on
            self.systemKeys.state = keys.state
            if requestPermission { self.permission() }
            DispatchQueue.main.async { [weak self, weak peer] in
                guard let self, let peer, self.receiver === peer else { return }
                self.refresh()
            }
        }
    }

    @objc private func permission() {
        if systemKeys.state == .on && !AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) {
            status.stringValue = "请在系统设置 → 隐私与安全性 → 辅助功能中允许 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "CC 远程")。未授权时使用窗口快捷键。"
        }
    }
    @objc private func releaseKeys() { desktop.releaseControl(pause: true) }
    @objc private func fullScreen() { window.toggleFullScreen(nil) }
    @objc private func toggleFit(_ button: NSButton) {
        desktop.fill.toggle()
        button.title = desktop.fill ? "保持比例" : "裁剪铺满"
    }
    func windowDidResignKey(_ notification: Notification) { desktop.releaseControl() }
    func releaseFocus() { desktop.releaseControl() }
    func windowWillClose(_ notification: Notification) {
        disconnect()
        owner?.closed(self)
    }
    @objc private func addTab() { owner?.newTab() }
    @objc func newWindowForTab(_ sender: Any?) { owner?.newTab() }

    private func stopStream(keepPause: Bool = false) {
        resize?.invalidate()
        watchdog?.invalidate()
        counter?.invalidate()
        desktop.stop(keepPause: keepPause)
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .abort) }
        receiver?.close()
        receiver = nil
        if let api, let sessionID { retirement = Task { await api.retire(sessionID) } }
        sessionID = nil
        smartSize = nil
        desktop.isHidden = true
        form.isHidden = false
    }

    @objc func disconnect() {
        task?.cancel()
        task = nil
        stopStream()
        connect.isEnabled = true
        if host != nil {
            display.isEnabled = true
            connect.title = "连接桌面"
            cancel.title = "更换主机"
            cancel.action = #selector(changeHost)
        } else { reset() }
        status.stringValue = "已断开。"
    }

    private func reset() {
        api = nil
        host = nil
        window.title = "CC 远程 · 新建连接"
        address.isEnabled = true
        code.isEnabled = true
        display.removeAllItems()
        display.addItem(withTitle: "连接后选择显示器")
        display.isEnabled = false
        connect.title = "读取显示器"
        cancel.isHidden = true
        cancel.title = "取消"
        cancel.action = #selector(disconnect)
    }

    @objc private func changeHost() { disconnect(); reset(); status.stringValue = "请输入新的主机链接。" }

    @objc private func begin() {
        guard connect.isEnabled else { return }
        connect.isEnabled = false
        display.isEnabled = false
        cancel.isHidden = false
        cancel.action = #selector(disconnect)
        cancel.title = "取消"
        status.stringValue = host == nil ? "正在读取显示器…" : "正在连接，等待主机发送画面…"
        task = Task {
            do {
                try Task.checkCancellation()
                if let host, let api {
                    await retirement?.value
                    try Task.checkCancellation()
                    retirement = nil
                    try await stream(host: host, api: api)
                } else {
                    let link = try Endpoint(address.stringValue, code: code.stringValue)
                    address.isEnabled = false
                    code.isEnabled = false
                    address.stringValue = link.origin.absoluteString
                    code.stringValue = ""
                    let service = HostAPI(link.origin)
                    let remote = try await service.load(link.token)
                    try Task.checkCancellation()
                    window.title = remote.name?.isEmpty == false ? remote.name! : (link.origin.host ?? "LanRemote Viewer")
                    host = remote
                    api = service
                    display.removeAllItems()
                    for (i, screen) in remote.displays.enumerated() {
                        display.addItem(withTitle: "\(i + 1) · \(screen.name)   \(screen.pixelWidth)×\(screen.pixelHeight)")
                    }
                    if remote.platform == "macos" { display.addItem(withTitle: "智能适配 · 创建或调整 Retina 2× 虚拟屏") }
                    display.selectItem(at: remote.displays.firstIndex { $0.primary == true } ?? 0)
                    display.isEnabled = true
                    connect.isEnabled = true
                    connect.title = "连接桌面"
                    cancel.title = "更换主机"
                    cancel.action = #selector(changeHost)
                    status.stringValue = remote.accessibility == false ? "主机未授权辅助功能，可能只能观看。" : "请选择显示器。智能适配会调整主机的虚拟屏，断开后保留。"
                }
            } catch {
                guard !Task.isCancelled else { return }
                disconnect()
                status.stringValue = (error as? ViewerError)?.message ?? "连接失败，请检查主机、网络和编码设置。"
            }
        }
    }

    private func stream(host: Host, api: HostAPI) async throws {
        let target: Display
        let codecChoice = codec.indexOfSelectedItem
        let qualityChoice = quality.indexOfSelectedItem
        let bitrateCap = caps[bitrate.indexOfSelectedItem]
        let audio = sound.state == .on
        let selectedRate = [0, 30, 60, 90, 120][fps.indexOfSelectedItem]
        if smart {
            let size = desktop.bounds.size
            let factor = min(4096 / max(size.width, size.height), max(1, 640 / size.width, 600 / size.height))
            let body: [String: Any] = ["width": Int((size.width * factor).rounded()), "height": Int((size.height * factor).rounded()), "hiDPI": true, "refreshRate": max(60, selectedRate)]
            let data = try await api.request("api/displays", body)
            target = try JSONDecoder().decode(Display.self, from: data)
            guard target.isVirtual == true, target.usable else { throw ViewerError("主机未能创建虚拟屏。") }
            try Task.checkCancellation()
            if selectedRate > 60 && (target.refreshRate ?? 0) < Double(selectedRate) - 0.5 {
                throw ViewerError("主机未确认高刷新率，请更新 LanRemote 主机或改选 60 fps。")
            }
            smartSize = size
        } else {
            guard host.displays.indices.contains(display.indexOfSelectedItem) else { throw ViewerError("请重新选择显示器。") }
            target = host.displays[display.indexOfSelectedItem]
        }
        let cap = min(Double(window.screen?.maximumFramesPerSecond ?? 60), (target.refreshRate ?? 60).rounded())
        let automatic = [120, 90, 60, 30].first { Double($0) <= cap } ?? 60
        let rate = selectedRate == 0 ? automatic : selectedRate
        let hevc = host.codecs?.contains("H265") == true && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        let preferred = [hevc ? "H265" : "H264", "H265", "H264"][codecChoice]
        let peer = Receiver()
        receiver = peer
        desktop.input.send = { [weak peer] data, hover in peer?.send(data, hover: hover) }
        peer.onFrame = { [weak self] image in self?.desktop.show(image) }
        peer.onFailure = { [weak self] error in self?.failed(error) }
        let sdp = try await peer.offer(codec: preferred, audio: audio)
        try Task.checkCancellation()
        var request: [String: Any] = ["displayID": target.id, "sdp": sdp, "fps": rate, "showCursor": false,
            "audio": audio, "clientId": api.clientID, "preferredCodec": preferred]
        if bitrateCap > 0 { request["maxBitrateMbps"] = bitrateCap }
        if codecChoice > 0 { request["codec"] = preferred }
        for (key, value) in target.limit(qualityChoice) { request[key] = value }
        let data = try await api.request("api/offer", request)
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        guard !Task.isCancelled else { Task { await api.retire(answer.sessionID) }; return }
        sessionID = answer.sessionID
        let actual = answer.sdp.contains(" H265/90000") ? "H.265" : "H.264"
        peer.onReady = { [weak self] in self?.connected(actual) }
        watchdog = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self, weak peer] _ in
            Task { @MainActor [weak self, weak peer] in
                guard let peer, self?.receiver === peer, !peer.ready else { return }
                self?.failed("未收到画面或输入通道未就绪，请检查 UDP 网络或尝试切换编码。")
            }
        }
        try await peer.apply(answer.sdp)
    }

    private func failed(_ message: String) { disconnect(); status.stringValue = message }
    private func connected(_ actual: String) {
        watchdog?.invalidate()
        form.isHidden = true
        desktop.isHidden = false
        bar.isHidden = false
        stats.stringValue = actual
        desktop.systemKeys = systemKeys.state == .on
        desktop.layoutSubtreeIfNeeded()
        desktop.start()
        lastSample = ProcessInfo.processInfo.systemUptime
        _ = receiver?.takeFrameCount()
        counter = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let peer = self.receiver else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let rate = Double(peer.takeFrameCount()) / max(0.01, now - self.lastSample)
                self.lastSample = now
                self.stats.stringValue = "\(actual) · \(self.desktop.resolution) · \(Int(rate.rounded())) fps"
            }
        }
        scheduleResize()
    }
    func windowDidResize(_ notification: Notification) { scheduleResize() }
    private func scheduleResize() {
        resize?.invalidate()
        guard window.attachedSheet == nil, let smartSize, receiver?.ready == true, desktop.bounds.size != smartSize else { return }
        resize = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.receiver?.ready == true, self.smart, self.desktop.bounds.size != self.smartSize else { return }
                self.refresh()
            }
        }
    }
}
