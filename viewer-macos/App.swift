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

@MainActor final class SessionWindow: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    private static let networkHint = "局域网直连可粘贴完整链接，或输入 IP、端口和口令。Tailscale HTTPS 免口令。"

    // Only describe the signaling origin. The media transport is negotiated separately.
    private static func signalingEntry(_ origin: URL) -> String {
        guard let host = origin.host, !host.isEmpty else { return "地址待确认" }
        let kind: String
        let port: Int
        switch origin.scheme?.lowercased() {
        case "https":
            kind = Tailnet.matches(host) ? "Tailscale HTTPS" : "普通 HTTPS"
            port = origin.port ?? 443
        case "http":
            kind = "直连地址"
            port = origin.port ?? 80
        default:
            return "地址待确认"
        }
        let name = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(kind) · \(name):\(port)"
    }

    private weak var owner: Viewer?
    private var retirement: Task<Void, Never>?
    private let bitrate = NSPopUpButton()
    private let caps = [0, 3, 5, 10, 15, 25, 35, 50]
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 660), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    private let desktop = Desktop(frame: .zero)
    private let form = NSStackView()
    private let bar = NSStackView()
    // A pasted link can itself contain a credential. Preview only its parsed origin.
    private let address = NSSecureTextField(), code = NSSecureTextField()
    private let entry = NSTextField(labelWithString: "连接地址 · 等待输入地址")
    private let display = NSPopUpButton(), quality = NSPopUpButton(), fps = NSPopUpButton(), codec = NSPopUpButton()
    private let sound = NSButton(checkboxWithTitle: "播放主机声音", target: nil, action: nil)
    private let natTraversal = NSButton(checkboxWithTitle: "Tailscale 中继时尝试 IPv4 打洞（实验）", target: nil, action: nil)
    private let stunField = NSTextField()
    private static let natHelp = "仅当本机到主机的 Tailscale 经 DERP 中继时，同时向多个 STUN 服务器查询本机公网 IPv4 并尝试直连，1.5 秒内没有响应的服务器会被跳过，3 秒内打不通就继续用 Tailscale。留空时使用内置服务器（哔哩哔哩、小米、Twilio、Cloudflare），这些服务商会看到你的公网 IP 和连接时间，看不到画面和输入内容。开着代理增强模式（Fake IP）时会自动跳过，需在代理中把 CC 远程设为直连并把这些域名排除出 Fake IP。不修改系统网络或代理设置。"
    private let systemKeys = NSButton(checkboxWithTitle: "接管系统快捷键（需辅助功能权限）", target: nil, action: nil)
    private let gestures = NSButton(checkboxWithTitle: "转发触控板手势", target: nil, action: nil)
    private let autoCapture = NSButton(checkboxWithTitle: "鼠标移入画面自动接管", target: nil, action: nil)
    private let clipboardBox = NSButton(checkboxWithTitle: "同步剪贴板文本", target: nil, action: nil)
    private var clipboard: ClipboardSync?

    // Non-sensitive input preferences; restoring them never triggers a permission prompt.
    private enum Pref: String {
        case systemKeys = "CCRemoteViewer.systemKeys", gestures = "CCRemoteViewer.forwardGestures", autoCapture = "CCRemoteViewer.autoCapture"
        case clipboard = "CCRemoteViewer.clipboard"
        var fallback: Bool { self != .systemKeys }
        var value: Bool { UserDefaults.standard.object(forKey: rawValue) as? Bool ?? fallback }
    }
    private static let inputHint = "如果 macOS 拦截了三指或四指手势，请用顶部浮条的“桌面操作”菜单。关闭自动接管后，首次单击仅接管画面。按 ⌃⌥Esc 可释放键鼠。"
    private static let gesturesHelp = "双指捏合或轻点两下缩放，三指或四指轻扫切换桌面或查看窗口，四指张开显示桌面。关闭后仍可滚动。"
    private static let autoCaptureHelp = "关闭后需单击画面才会接管键鼠。按 ⌃⌥Esc 可释放。"
    private let status = NSTextField(wrappingLabelWithString: "输入地址后，点击“读取显示器”选择远程屏幕。")
    private let state = NSTextField(labelWithString: "本机控制")
    private let stats = NSTextField(labelWithString: "等待首帧…")
    private lazy var connect = NSButton(title: "读取显示器", target: self, action: #selector(begin))
    private weak var fitButton: NSButton?

    private static let toolbarItems: [(String, String, Selector)] = [
        ("cursorarrow.rays", "释放键鼠（⌃⌥Esc）", #selector(releaseKeys)),
        ("rectangle.3.group", "桌面操作：切换空间、调度中心等", #selector(desktopActions(_:))),
        ("gauge.with.dots.needle.33percent", "性能与网络", #selector(showStats(_:))),
        ("slider.horizontal.3", "连接设置", #selector(settings)),
        ("arrow.clockwise", "刷新画面", #selector(refresh)),
        ("plus.rectangle.on.rectangle", "新建标签页", #selector(addTab)),
        ("crop", "裁剪铺满", #selector(toggleFit(_:))),
        ("arrow.up.left.and.arrow.down.right", "全屏", #selector(fullScreen)),
        ("xmark.circle.fill", "断开连接", #selector(disconnect)),
    ]

    // Borderless accessory-bar button: native hover + pressed highlight, SF Symbol only.
    private static func toolbarButton(_ symbol: String, help: String, target: AnyObject, action: Selector) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        let button = NSButton(image: image ?? NSImage(), target: target, action: action)
        button.bezelStyle = .accessoryBarAction
        button.showsBorderOnlyWhileMouseInside = true
        button.imagePosition = .imageOnly
        button.contentTintColor = .labelColor
        button.toolTip = help
        button.setAccessibilityLabel(help)
        button.widthAnchor.constraint(equalToConstant: 30).isActive = true
        button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return button
    }
    private lazy var cancel = NSButton(title: "取消", target: self, action: #selector(disconnect))
    private lazy var trust = NSButton(title: "设为可信主机…", target: self, action: #selector(toggleTrust))
    private var pairingTask: Task<Void, Never>?
    private var api: HostAPI?
    private var host: Host?
    private var receiver: Receiver?
    private var sessionID: String?
    private var task: Task<Void, Never>?
    private var resize: Timer?, watchdog: Timer?, counter: Timer?
    private var lastSample: TimeInterval = 0
    private var link: LinkStats?, hostStats: HostStats?, decodedFps = 0, streamCodec = ""
    private var natNote = "未开启"
    private let statsPopover = NSPopover()
    private var statsValues = [NSTextField](), statsNote = NSTextField(wrappingLabelWithString: "")
    private var smartSize: CGSize?
    private var smart: Bool { host?.platform == "macos" && display.indexOfSelectedItem == host?.displays.count }

    private var signalingOrigin: URL?
    var connectedToHost: Bool { receiver != nil }
    func matches(_ origin: URL) -> Bool { connectedToHost && origin == signalingOrigin }

    func controlTextDidChange(_ notification: Notification) {
        updateEntry()
    }

    private func updateEntry() {
        let raw = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = signalingOrigin ?? (try? Endpoint(raw, code: "").origin)
        let summary = origin.map { Self.signalingEntry($0) } ?? (raw.isEmpty ? "等待输入地址" : "请检查地址或链接")
        entry.stringValue = "连接地址 · \(summary)"
    }

    func prefill(_ raw: String) {
        guard !raw.isEmpty else { return }
        address.stringValue = raw
        updateEntry()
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
        viewer.window.setContentSize(viewer.window.contentMinSize)
        for (raw, expected) in [
            ("192.0.2.1:7444/t/example", "直连地址 · 192.0.2.1:7444"),
            ("https://mac.test.ts.net:7443", "Tailscale HTTPS · mac.test.ts.net:7443"),
            ("https://mac.ts.net.example.org/?token=example", "普通 HTTPS · mac.ts.net.example.org:443")
        ] {
            viewer.address.stringValue = raw
            viewer.updateEntry()
            precondition(viewer.entry.stringValue == "连接地址 · \(expected)")
        }
        root.layoutSubtreeIfNeeded()
        precondition(root.bounds.contains(viewer.form.frame))
        // Worst case at 760×500: three-line status and both input rows must stay on screen.
        let savedStatus = viewer.status.stringValue
        viewer.status.stringValue = String(repeating: "未收到画面或输入通道未就绪，请检查 UDP 网络或尝试切换编码。", count: 3)
        root.layoutSubtreeIfNeeded()
        precondition(root.bounds.contains(viewer.form.frame), "连接表单在最小窗口溢出")
        for box in [viewer.systemKeys, viewer.gestures, viewer.autoCapture, viewer.clipboardBox] {
            precondition(root.bounds.contains(box.convert(box.bounds, to: root)) && box.target === viewer, "键鼠输入开关不可见")
        }
        precondition([viewer.natTraversal, viewer.stunField].allSatisfy { root.bounds.contains($0.convert($0.bounds, to: root)) } && viewer.natTraversal.target === viewer, "跨网直连设置不可见")
        viewer.trust.isHidden = false
        viewer.trust.title = "✓ 可信主机 · 忘记…"
        root.layoutSubtreeIfNeeded()
        precondition(root.bounds.contains(viewer.trust.convert(viewer.trust.bounds, to: root)) && viewer.trust.target === viewer, "可信主机按钮不可见")
        viewer.trust.isHidden = true
        viewer.status.stringValue = savedStatus
        let menu = viewer.desktopActionsMenu()
        precondition(menu.items.map(\.title) == RemoteAction.allCases.map(\.rawValue) && menu.items.allSatisfy { $0.target === viewer }, "桌面操作菜单不完整")
        precondition(viewer.bar.arrangedSubviews.contains { ($0 as? NSButton)?.action == #selector(desktopActions(_:)) }, "浮条缺少桌面操作")
        precondition(viewer.bar.arrangedSubviews.contains { ($0 as? NSButton)?.action == #selector(showStats(_:)) }, "浮条缺少性能与网络")
        viewer.address.stringValue = ""
        viewer.updateEntry()
        viewer.form.isHidden = true
        viewer.desktop.isHidden = false
        viewer.state.stringValue = "远程控制 · 系统快捷键"
        viewer.stats.stringValue = "H.265 · 2560×1440 · 120 fps"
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
        form.spacing = 11
        form.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: "连接远程桌面")
        title.font = .systemFont(ofSize: 24, weight: .semibold)
        let mark = NSImageView(image: NSImage(systemSymbolName: "display", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 22, weight: .semibold))!)
        mark.contentTintColor = .controlAccentColor
        let heading = NSStackView(views: [mark, title])
        heading.spacing = 10
        form.addArrangedSubview(heading)
        form.setCustomSpacing(12, after: heading)
        // Fixed-width captions keep every settings row on one column, like a native form.
        func caption(_ text: String) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            label.textColor = .secondaryLabelColor
            label.alignment = .right
            label.widthAnchor.constraint(equalToConstant: 72).isActive = true
            return label
        }
        address.placeholderString = "粘贴完整链接，或输入 IP 地址和端口"
        address.setAccessibilityLabel("主机链接或 IP 地址和端口")
        address.delegate = self
        code.placeholderString = "访问口令"
        address.widthAnchor.constraint(equalToConstant: 374).isActive = true
        code.widthAnchor.constraint(equalToConstant: 118).isActive = true
        let fields = NSStackView(views: [address, code])
        entry.font = .systemFont(ofSize: 12, weight: .medium)
        entry.lineBreakMode = .byTruncatingMiddle
        let hint = NSTextField(wrappingLabelWithString: Self.networkHint)
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        let network = NSStackView(views: [fields, entry, hint])
        network.orientation = .vertical
        network.alignment = .leading
        network.spacing = 5
        entry.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true
        hint.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true
        form.addArrangedSubview(network)
        display.addItem(withTitle: "连接后选择显示器")
        display.widthAnchor.constraint(equalToConstant: 400).isActive = true
        display.isEnabled = false
        form.addArrangedSubview(NSStackView(views: [caption("远程显示器"), display]))
        quality.addItems(withTitles: ["原始", "均衡", "极速"])
        quality.selectItem(at: 1)
        fps.addItems(withTitles: ["自动帧率", "30 fps", "60 fps", "90 fps", "120 fps"])
        codec.addItems(withTitles: ["自动编码", "H.265", "H.264"])
        form.addArrangedSubview(NSStackView(views: [caption("串流画质"), quality, fps, codec]))
        bitrate.addItems(withTitles: caps.map { $0 == 0 ? "默认码率" : "\($0) Mbps" })
        sound.state = .on
        form.addArrangedSubview(NSStackView(views: [caption("码率上限"), bitrate, sound]))
        natTraversal.toolTip = Self.natHelp
        natTraversal.target = self
        natTraversal.action = #selector(natChanged)
        natTraversal.state = UserDefaults.standard.bool(forKey: "CCRemoteViewer.natTraversal") ? .on : .off
        stunField.placeholderString = "留空使用内置服务器"
        stunField.toolTip = Self.natHelp
        stunField.setAccessibilityLabel("STUN 服务器，最多 3 个，用逗号分隔")
        stunField.stringValue = UserDefaults.standard.string(forKey: "CCRemoteViewer.stunServers") ?? ""
        stunField.isEnabled = natTraversal.state == .on
        stunField.widthAnchor.constraint(equalToConstant: 170).isActive = true
        form.addArrangedSubview(NSStackView(views: [caption("跨网直连"), natTraversal, stunField]))
        gestures.toolTip = Self.gesturesHelp
        autoCapture.toolTip = Self.autoCaptureHelp
        clipboardBox.toolTip = "移入画面时把本机新复制的文本交给主机，移出时取回主机新复制的文本。密码管理器标记的内容不会同步。"
        for (pref, box) in [(Pref.systemKeys, systemKeys), (.gestures, gestures), (.autoCapture, autoCapture), (.clipboard, clipboardBox)] {
            box.state = pref.value ? .on : .off
            box.target = self
            box.action = #selector(inputChanged(_:))
        }
        let inputs = NSStackView(views: [NSStackView(views: [systemKeys, clipboardBox]), NSStackView(views: [gestures, autoCapture])])
        inputs.orientation = .vertical
        inputs.alignment = .leading
        inputs.spacing = 4
        let inputRow = NSStackView(views: [caption("键鼠输入"), inputs])
        inputRow.alignment = .firstBaseline
        form.addArrangedSubview(inputRow)
        let help = NSTextField(wrappingLabelWithString: Self.inputHint)
        help.font = .systemFont(ofSize: 11.5)
        help.textColor = .secondaryLabelColor
        help.preferredMaxLayoutWidth = 495
        help.widthAnchor.constraint(equalToConstant: 495).isActive = true
        form.addArrangedSubview(help)
        connect.keyEquivalent = "\r"
        cancel.isHidden = true
        for button in [connect, cancel] { button.controlSize = .large }
        connect.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        form.setCustomSpacing(14, after: help)
        trust.isHidden = true
        trust.bezelStyle = .inline
        trust.toolTip = "配对后，这台 Mac 以后连接该主机无需口令。需在主机上核对配对码。"
        form.addArrangedSubview(NSStackView(views: [connect, cancel, trust]))
        status.preferredMaxLayoutWidth = 495
        status.maximumNumberOfLines = 3
        form.addArrangedSubview(status)
        desktop.addSubview(bar)
        desktop.toolbar = bar
        bar.orientation = .horizontal
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.appearance = NSAppearance(named: .darkAqua)
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(white: 0.11, alpha: 0.94).cgColor
        bar.layer?.cornerRadius = 12
        bar.layer?.cornerCurve = .continuous
        bar.layer?.borderWidth = 0.5
        bar.layer?.borderColor = NSColor(white: 1, alpha: 0.12).cgColor
        bar.layer?.shadowColor = NSColor.black.cgColor
        bar.layer?.shadowOpacity = 0.35
        bar.layer?.shadowRadius = 10
        bar.layer?.shadowOffset = CGSize(width: 0, height: -3)
        bar.edgeInsets = NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 6)
        bar.spacing = 2
        let liveDot = NSImageView(image: NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 7, weight: .regular))!)
        liveDot.contentTintColor = .systemGreen
        bar.addArrangedSubview(liveDot)
        bar.setCustomSpacing(6, after: liveDot)
        state.font = .systemFont(ofSize: 12, weight: .semibold)
        stats.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        stats.textColor = .secondaryLabelColor
        for label in [state, stats] { bar.addArrangedSubview(label) }
        bar.setCustomSpacing(8, after: state)
        bar.setCustomSpacing(10, after: stats)
        for (symbol, help, action) in Self.toolbarItems {
            let button = Self.toolbarButton(symbol, help: help, target: self, action: action)
            if action == #selector(disconnect) { button.contentTintColor = .systemRed }
            if action == #selector(toggleFit(_:)) { fitButton = button }
            if action == #selector(addTab) || action == #selector(disconnect) {
                let gap = NSBox()
                gap.boxType = .separator
                gap.heightAnchor.constraint(equalToConstant: 16).isActive = true
                bar.addArrangedSubview(gap)
            }
            bar.addArrangedSubview(button)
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
        alert.icon = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 32, weight: .regular))
        alert.informativeText = "画质、帧率、编码或声音变化时只重连当前桌面；只改键鼠输入选项会立即生效，不中断画面。智能适配会创建或调整主机虚拟屏。"
        let originals = [display, quality, fps, bitrate, codec]
        let choices = originals.map { original -> NSPopUpButton in
            let copy = NSPopUpButton()
            copy.addItems(withTitles: original.itemTitles)
            copy.selectItem(at: original.indexOfSelectedItem)
            return copy
        }
        let audio = NSButton(checkboxWithTitle: sound.title, target: nil, action: nil)
        audio.state = sound.state
        let inputOriginals = [systemKeys, gestures, autoCapture]
        let inputChoices = inputOriginals.map { original -> NSButton in
            let copy = NSButton(checkboxWithTitle: original.title, target: nil, action: nil)
            copy.state = original.state
            copy.toolTip = original.toolTip
            return copy
        }
        var rows: [[NSView]] = zip(["显示器", "画质", "帧率", "码率上限", "编码"], choices).map {
            [NSTextField(labelWithString: $0.0), $0.1]
        }
        if let signalingOrigin {
            let summary = NSTextField(labelWithString: Self.signalingEntry(signalingOrigin))
            summary.lineBreakMode = .byTruncatingMiddle
            summary.toolTip = summary.stringValue
            summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            rows.insert([NSTextField(labelWithString: "连接地址"), summary], at: 0)
        }
        let inputHint = NSTextField(wrappingLabelWithString: Self.inputHint)
        inputHint.font = .systemFont(ofSize: 11)
        inputHint.textColor = .secondaryLabelColor
        inputHint.preferredMaxLayoutWidth = 310
        rows += [[NSView(), audio], [NSTextField(labelWithString: "键鼠输入"), inputChoices[0]]]
        rows += inputChoices.dropFirst().map { [NSView(), $0] }
        rows += [[NSView(), inputHint]]
        let grid = NSGridView(views: rows)
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).width = 310
        grid.rowSpacing = 9
        grid.frame.size = grid.fittingSize
        alert.accessoryView = grid
        alert.addButton(withTitle: "应用")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self, weak peer] result in
            guard let self, let peer, self.receiver === peer, peer.ready else { return }
            guard result == .alertFirstButtonReturn else { self.scheduleResize(); return }
            let videoChanged = audio.state != self.sound.state ||
                zip(originals, choices).contains(where: { $0.0.indexOfSelectedItem != $0.1.indexOfSelectedItem })
            for (original, choice) in zip(inputOriginals, inputChoices) where original.state != choice.state {
                original.state = choice.state
                self.inputChanged(original)
            }
            self.applyInputPreferences()
            guard videoChanged else { self.scheduleResize(); return }
            for (original, choice) in zip(originals, choices) { original.selectItem(at: choice.indexOfSelectedItem) }
            self.sound.state = audio.state
            DispatchQueue.main.async { [weak self, weak peer] in
                guard let self, let peer, self.receiver === peer else { return }
                self.refresh()
            }
        }
    }

    // 仅保存本次改动，避免旧窗口覆盖其他窗口刚更新的偏好。
    @objc private func natChanged() {
        let save = { [weak self] in
            guard let self else { return }
            UserDefaults.standard.set(self.natTraversal.state == .on, forKey: "CCRemoteViewer.natTraversal")
            self.stunField.isEnabled = self.natTraversal.state == .on
        }
        guard natTraversal.state == .on, window.attachedSheet == nil else { save(); return }
        // 开启前明确告知第三方能看到什么，取消则保持关闭。
        let alert = NSAlert()
        alert.messageText = "开启跨网 IPv4 打洞（实验）？"
        alert.informativeText = Self.natHelp
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        alert.addButton(withTitle: "开启")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response != .alertSecondButtonReturn { self?.natTraversal.state = .off }
            save()
        }
    }

    // 只在用户开启、信令走 Tailscale 且本机看到当前经 DERP 中继时才使用 STUN，避免无谓暴露公网 IP。
    // 返回交给主机的域名列表和交给本机 WebRTC 的已解析地址；不使用时两者为空，原因写入 natNote 供性能面板显示。
    private func stunServers() async -> (names: [String], resolved: [String]) {
        UserDefaults.standard.set(stunField.stringValue, forKey: "CCRemoteViewer.stunServers")
        let custom = stunField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let servers = custom.isEmpty ? NatTraversal.builtIn : NatTraversal.servers(custom)
        guard natTraversal.state == .on else { natNote = "未开启"; return ([], []) }
        guard !servers.isEmpty else { natNote = "未使用 · STUN 列表无效"; return ([], []) }
        guard let origin = signalingOrigin, origin.scheme == "https", let name = origin.host, Tailnet.matches(name) else {
            natNote = "未使用 · 非 Tailscale 连接"; return ([], [])
        }
        let relayed = await Task.detached { Tailnet.status().flatMap { Tailnet.relayed(name, status: $0) } }.value
        guard relayed == true else { natNote = relayed == false ? "未使用 · Tailscale 已直连" : "未使用 · 无法判断 Tailscale 路径"; return ([], []) }
        // 解析可能被 DNS 拖住，最多等 1 秒，超时按失败处理。
        let lookup = await withTaskGroup(of: (servers: [String], proxied: Bool)?.self) { group in
            group.addTask { await Task.detached { NatTraversal.resolve(servers) }.value }
            group.addTask { try? await Task.sleep(nanoseconds: 1_000_000_000); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let lookup else { natNote = "已跳过 · STUN 域名解析超时"; return ([], []) }
        if lookup.proxied {
            natNote = "已跳过 · 代理增强模式（Fake IP）"
            return ([], [])
        }
        guard !lookup.servers.isEmpty else { natNote = "已跳过 · STUN 域名解析失败"; return ([], []) }
        natNote = "已尝试 · \(lookup.servers.count) 个 STUN 服务器"
        return (servers, lookup.servers)
    }

    @objc private func inputChanged(_ box: NSButton) {
        let pref: Pref = box === systemKeys ? .systemKeys : box === gestures ? .gestures : box === clipboardBox ? .clipboard : .autoCapture
        UserDefaults.standard.set(box.state == .on, forKey: pref.rawValue)
        guard box === systemKeys, box.state == .on else { return }
        if !AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) {
            status.stringValue = "请在系统设置 → 隐私与安全性 → 辅助功能中允许 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "CC 远程")。未授权时使用窗口快捷键。"
        }
    }

    private func applyInputPreferences() {
        desktop.systemKeys = systemKeys.state == .on
        desktop.forwardGestures = gestures.state == .on
        desktop.autoCapture = autoCapture.state == .on
    }

    private func desktopActionsMenu() -> NSMenu {
        let menu = NSMenu(title: "桌面操作")
        for action in RemoteAction.allCases {
            let item = NSMenuItem(title: action.rawValue, action: #selector(sendRemoteAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action.rawValue
            menu.addItem(item)
        }
        return menu
    }

    // Fallback for gestures macOS keeps for itself (Spaces, Mission Control…).
    @objc private func desktopActions(_ sender: NSButton) {
        guard receiver?.ready == true else { return }
        desktopActionsMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY + 6 : -6), in: sender)
    }

    @objc private func sendRemoteAction(_ item: NSMenuItem) {
        guard receiver?.ready == true, let raw = item.representedObject as? String, let action = RemoteAction(rawValue: raw) else { return }
        desktop.performRemoteAction(action)
    }

    private func statsRows() -> [(String, String)] {
        let unknown = "未知"
        let entry = signalingOrigin.map { Self.signalingEntry($0).components(separatedBy: " · ")[0] } ?? unknown
        return [
            ("媒体路径", link?.path == "Tailscale 隧道" ? hostStats?.tailscale ?? "Tailscale 隧道" : link?.path ?? unknown),
            ("信令入口", entry),
            ("往返时延", link?.rttMs.map { "\($0) ms" } ?? unknown),
            ("接收码率", link?.mbps.map { String(format: "%.1f Mbps", $0) } ?? unknown),
            ("视频丢包", link?.lossPercent.map { String(format: "%.1f%%", $0) } ?? unknown),
            ("主机采集", hostStats?.captureFPS.map { "\($0) fps" } ?? unknown),
            ("主机编码", hostStats?.encodedFPS.map { "\($0) fps" } ?? unknown),
            ("本机解码", "\(decodedFps) fps"),
            ("画面尺寸", desktop.resolution),
            ("视频编码", streamCodec),
            ("跨网打洞", natNote),
        ]
    }

    private func renderStats() {
        let rtt = link?.rttMs.map { " · \($0) ms" } ?? ""
        stats.stringValue = "\(streamCodec) · \(desktop.resolution) · \(decodedFps) fps\(rtt)"
        guard statsPopover.isShown else { return }
        for (label, row) in zip(statsValues, statsRows()) { label.stringValue = row.1 }
        statsNote.stringValue = link?.path == "Tailscale 隧道" && hostStats?.tailscale == nil
            ? "媒体经过 Tailscale，无法判断底层是直连还是 DERP 中继。"
            : "每秒刷新，重连后清零。不显示真实 IP 和设备域名。"
    }

    @objc private func showStats(_ sender: NSButton) {
        guard receiver?.ready == true else { return }
        if statsPopover.isShown { statsPopover.performClose(nil); return }
        let rows = statsRows()
        statsValues = rows.map { _ in
            let value = NSTextField(labelWithString: "")
            value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            return value
        }
        let grid = NSGridView(views: zip(rows, statsValues).map { row, value -> [NSView] in
            let name = NSTextField(labelWithString: row.0)
            name.textColor = .secondaryLabelColor
            name.font = .systemFont(ofSize: 12)
            return [name, value]
        })
        grid.rowSpacing = 6
        grid.columnSpacing = 14
        grid.column(at: 0).xPlacement = .trailing
        statsNote.font = .systemFont(ofSize: 11)
        statsNote.textColor = .tertiaryLabelColor
        statsNote.preferredMaxLayoutWidth = 230
        let stack = NSStackView(views: [grid, statsNote])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        let controller = NSViewController()
        controller.view = stack
        statsPopover.contentViewController = controller
        statsPopover.behavior = .transient
        statsPopover.show(relativeTo: sender.bounds, of: sender, preferredEdge: sender.isFlipped ? .maxY : .minY)
        renderStats()
    }

    @objc private func releaseKeys() { desktop.releaseControl(pause: true) }
    @objc private func fullScreen() { window.toggleFullScreen(nil) }
    @objc private func toggleFit(_ sender: Any?) {
        desktop.fill.toggle()
        guard let button = fitButton else { return }
        let help = desktop.fill ? "保持比例" : "裁剪铺满"
        let symbol = desktop.fill ? "aspectratio" : "crop"
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        button.toolTip = help
        button.setAccessibilityLabel(help)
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
        clipboard?.stop()
        clipboard = nil
        statsPopover.performClose(nil)
        link = nil
        hostStats = nil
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

    // 旧主机不支持配对时隐藏入口，保留手动口令流程。
    private func updateTrust() {
        trust.isHidden = host?.pairingSupported != true
        trust.title = api?.isTrusted == true ? "✓ 可信主机 · 忘记…" : "设为可信主机…"
    }

    @objc private func toggleTrust() {
        guard let api, window.attachedSheet == nil else { return }
        if api.isTrusted {
            let alert = NSAlert()
            alert.messageText = "忘记这台主机？"
            alert.informativeText = "本机将删除配对密钥，下次连接需要口令。主机上的记录需在主机菜单栏「可信设备」中撤销。"
            alert.addButton(withTitle: "取消").keyEquivalent = "\r"
            alert.addButton(withTitle: "忘记").hasDestructiveAction = true
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertSecondButtonReturn else { return }
                api.forgetPairing()
                self?.updateTrust()
            }
            return
        }
        trust.isEnabled = false
        pairingTask = Task { [weak self] in
            defer { self?.trust.isEnabled = true }
            do {
                let name = Foundation.Host.current().localizedName ?? "Mac"
                let request = try await api.requestPairing(deviceName: name)
                guard let self, let code = request["code"] as? String, !Task.isCancelled else { return }
                let alert = NSAlert()
                alert.messageText = "请在主机上核对配对码"
                alert.informativeText = "主机会弹出确认窗口。配对码一致时，在主机上点「允许」。5 分钟内有效。"
                let label = NSTextField(labelWithString: code)
                label.font = .monospacedSystemFont(ofSize: 30, weight: .semibold)
                label.alignment = .center
                label.setAccessibilityLabel("配对码 " + code.map(String.init).joined(separator: " "))
                label.frame = NSRect(x: 0, y: 0, width: 260, height: 40)
                alert.accessoryView = label
                alert.addButton(withTitle: "取消")
                alert.beginSheetModal(for: self.window) { [weak self] _ in self?.pairingTask?.cancel() }
                // 主机确认后设备出现在可信列表；轮询到过期为止，取消或关窗即停止。
                for _ in 0..<300 where !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    if try await api.pairingStatus()["trusted"] as? Bool == true {
                        if let sheet = self.window.attachedSheet { self.window.endSheet(sheet) }
                        self.status.stringValue = "已设为可信主机。以后连接无需口令，可随时在此忘记。"
                        self.updateTrust()
                        return
                    }
                }
                if !Task.isCancelled, let sheet = self.window.attachedSheet {
                    self.window.endSheet(sheet)
                    self.status.stringValue = "配对码已过期，请重新发起。"
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                if let sheet = self.window.attachedSheet { self.window.endSheet(sheet) }
                self.status.stringValue = (error as? ViewerError)?.message ?? "配对失败，请稍后重试。"
            }
        }
    }

    private func reset() {
        api = nil
        host = nil
        signalingOrigin = nil
        updateEntry()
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
        pairingTask?.cancel()
        trust.isHidden = true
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
                    signalingOrigin = link.origin
                    updateEntry()
                    let service = HostAPI(link.origin)
                    let remote = try await service.load(link.token)
                    try Task.checkCancellation()
                    window.title = remote.name?.isEmpty == false ? remote.name! : (link.origin.host ?? "LanRemote Viewer")
                    host = remote
                    api = service
                    display.removeAllItems()
                    for (i, screen) in remote.displays.enumerated() {
                        display.addItem(withTitle: "\(i + 1) · \(screen.name)   \(screen.pixelWidth)×\(screen.pixelHeight)\(screen.degradedNote ?? "")")
                    }
                    if remote.platform == "macos" { display.addItem(withTitle: "智能适配 · 创建或调整 Retina 2× 虚拟屏") }
                    display.selectItem(at: remote.displays.firstIndex { $0.primary == true } ?? 0)
                    display.isEnabled = true
                    connect.isEnabled = true
                    connect.title = "连接桌面"
                    cancel.title = "更换主机"
                    cancel.action = #selector(changeHost)
                    status.stringValue = remote.accessibility == false ? "主机未授权辅助功能，可能只能观看。" : "请选择显示器。智能适配会调整主机的虚拟屏，断开后保留。"
                    updateTrust()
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
        peer.onCursor = { [weak self] name in self?.desktop.remoteCursor = name }
        let stun = await stunServers()
        try Task.checkCancellation()
        let sdp = try await peer.offer(codec: preferred, audio: audio, stun: stun.resolved)
        try Task.checkCancellation()
        var request: [String: Any] = ["displayID": target.id, "sdp": sdp, "fps": rate, "showCursor": false,
            "audio": audio, "clientId": api.clientID, "preferredCodec": preferred]
        if bitrateCap > 0 { request["maxBitrateMbps"] = bitrateCap }
        if !stun.names.isEmpty { request["natTraversal"] = true; request["stunServers"] = stun.names }
        if codecChoice > 0 { request["codec"] = preferred }
        for (key, value) in target.limit(qualityChoice) { request[key] = value }
        let offerResponse = try await api.requestWithResponse("api/offer", request)
        let answer = try JSONDecoder().decode(Answer.self, from: offerResponse.data)
        try api.verifyHostIdentity(sessionID: answer.sessionID,
                                   offerSDP: sdp,
                                   answerSDP: answer.sdp,
                                   signature: offerResponse.headers["x-tailremote-host-signature"],
                                   requestNonce: offerResponse.requestNonce)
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
        streamCodec = actual
        link = nil
        clipboard = api.map { ClipboardSync(api: $0) }
        desktop.controlChanged = { [weak self] on in
            guard let self, self.clipboardBox.state == .on, let clipboard = self.clipboard else { return }
            if on { clipboard.push() } else { clipboard.pull() }
        }
        applyInputPreferences()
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
                let link = await peer.linkStats(previous: self.link)
                // 主机统计走信令 HTTP，只在面板打开时每秒拉取。
                var host: HostStats?
                if self.statsPopover.isShown, let api = self.api, let id = self.sessionID { host = await api.hostStats(id) }
                guard peer === self.receiver else { return }
                self.link = link
                if let host { self.hostStats = host }
                self.decodedFps = Int(rate.rounded())
                self.renderStats()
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
