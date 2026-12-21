import AppKit
import VideoToolbox

@MainActor public final class Viewer: NSObject {
    private var sessions = [SessionWindow]()
    public override init() { super.init() }
    public var lanInterfaceIP: (String) -> UInt32? = { _ in nil }
    public var chooseNearby: @MainActor (NSWindow) async throws -> String? = { _ in nil }
    // 一体版由主机侧注入，用于防止两台 Mac 互相控制形成画面无限嵌套。
    public var localHostID: () -> String? = { nil }
    public var isControlledBy: (String) -> Bool = { _ in false }
    public func isViewing(hostID: String) -> Bool { sessions.contains { $0.connectedToHost && $0.hostID == hostID } }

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

    public static func checkLayout() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let app = Viewer()
        let first = app.create(), second = app.create()
        first.checkLayout()
        second.checkLayout()
        // 浮条位置各窗口独立。
        first.placeChrome(center: .zero)
        precondition(first.chromeAnchor != nil && second.chromeAnchor == nil, "浮条位置在窗口间串用")
        first.resetChrome()
        precondition(first.window !== second.window && app.sessions.count == 2)
        first.window.close()
        precondition(app.sessions.count == 1 && app.sessions.first === second)
        second.window.close()
        precondition(app.sessions.isEmpty)
    }
}

@MainActor final class SessionWindow: NSObject, NSWindowDelegate, NSTextFieldDelegate, NSPopoverDelegate {
    private static let networkHint = "同一局域网只需输入六位访问口令，再确认附近设备。也可粘贴完整链接，或填写地址和口令。"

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
    private lazy var chrome = FloatingBar(content: bar)
    // 浮条位置每个窗口独立、不持久化。nil 为默认顶部居中；否则为浮条中心在画面中的比例（x 从左、y 从上）。
    private(set) var chromeAnchor: CGPoint?
    private let grip = BarGrip()
    private let chromeGuide = NSLayoutGuide()
    private var chromeDefault = [NSLayoutConstraint](), chromePlaced = [NSLayoutConstraint]()
    private var chromeDragOrigin: CGPoint?
    // 低于状态文字的抗压缩（248/249）：夹边时只平移浮条，不挤压文字和按钮。
    private static let chromePositionPriority = NSLayoutConstraint.Priority(200)
    // A pasted link can itself contain a credential. Preview only its parsed origin.
    private let address = NSSecureTextField(), code = NSSecureTextField()
    private let entry = NSTextField(labelWithString: "等待输入访问口令或地址")
    private let display = NSPopUpButton(), quality = NSPopUpButton(), fps = NSPopUpButton(), codec = NSPopUpButton()
    private let sound = NSButton(checkboxWithTitle: "播放主机声音", target: nil, action: nil)
    private let systemKeys = NSButton(checkboxWithTitle: "接管系统快捷键（需辅助功能权限）", target: nil, action: nil)
    private let gestures = NSButton(checkboxWithTitle: "转发双指手势", target: nil, action: nil)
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
    private static let inputHint = "切换远程桌面、打开调度中心或显示桌面，请点浮条「桌面操作」。三指和四指手势留给本机。按 ⌃⌥Esc 可释放键鼠。"
    private static let gesturesHelp = "双指捏合、轻点两下或旋转作用于远程画面。关闭后仍可双指滚动。"
    private static let autoCaptureHelp = "关闭后需单击画面才会接管键鼠。按 ⌃⌥Esc 可释放。"
    private let status = NSTextField(wrappingLabelWithString: "点“连接”后，可在浮条调整显示器和画质。拖动左侧把手可移动浮条。")
    private let state = NSTextField(labelWithString: "本机控制")
    private let stats = NSTextField(labelWithString: "等待首帧…")
    private lazy var connect = NSButton(title: "连接", target: self, action: #selector(begin))
    private weak var fitButton: NSButton?, muteButton: NSButton?

    // 按用途分组，组间用分隔线：桌面操作入口 | 画面与键鼠 | 会话 | 断开。
    // 低频的刷新、连接设置、新建标签页收进「更多」，减少浮条对远程画面的遮挡。
    private static let toolbarGroups: [[(String, String, Selector)]] = [
        [("chevron.down", "桌面操作", #selector(desktopActions(_:)))],
        [("cursorarrow.rays", "释放键鼠（⌃⌥Esc）", #selector(releaseKeys)),
         ("display.2", "切换显示器", #selector(switchDisplay(_:))),
         ("crop", "裁剪铺满", #selector(toggleFit(_:))),
         ("arrow.up.left.and.arrow.down.right", "全屏", #selector(fullScreen))],
        [("speaker.wave.2.fill", "静音主机声音", #selector(toggleMute(_:))),
         ("gauge.with.dots.needle.33percent", "性能与网络", #selector(showStats(_:))),
         ("ellipsis.circle", "更多", #selector(moreActions(_:)))],
        [("xmark.circle.fill", "断开连接", #selector(disconnect))],
    ]
    private static let menuButtons: Set<Selector> = [#selector(desktopActions(_:)), #selector(switchDisplay(_:)), #selector(moreActions(_:))]

    private static func toolbarButton(_ symbol: String, help: String, target: AnyObject, action: Selector) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        let button = NSButton(image: image ?? NSImage(), target: target, action: action)
        button.bezelStyle = .accessoryBarAction
        button.showsBorderOnlyWhileMouseInside = true
        if menuButtons.contains(action) { button.setAccessibilityRole(.menuButton) }
        if action == #selector(desktopActions(_:)) {
            // 唯一带文字的入口，常驻底板，远程画面上一眼可见。
            button.title = help
            button.font = .systemFont(ofSize: 12, weight: .medium)
            button.imagePosition = .imageTrailing
            button.showsBorderOnlyWhileMouseInside = false
        } else {
            button.imagePosition = .imageOnly
            button.widthAnchor.constraint(equalToConstant: 30).isActive = true
        }
        button.contentTintColor = .labelColor
        button.toolTip = action == #selector(desktopActions(_:)) ? "切换远程桌面、打开调度中心、应用窗口或显示桌面" : help
        button.setAccessibilityLabel(help)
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
    private var link: LinkStats?, hostStats: HostStats?, decodedFps: Int?, streamCodec = ""
    private var decodedRate: String { decodedFps.map { "\($0) fps" } ?? "未知" }
    private let statsPopover = NSPopover()
    private let linkPoll = StatsPoll(), hostPoll = StatsPoll()
    private var statsValues = [NSTextField](), statsNote = NSTextField(wrappingLabelWithString: "")
    private var smartSize: CGSize?
    private var fitConfirmed = false
    private var fitStarted = false
    private var smart: Bool { host?.platform == "macos" && display.indexOfSelectedItem == host?.displays.count }

    private var privacyNumber: UInt64 = 0
    private var privacyRequested = false
    private var privacyConfirmed = false
    private var privacyTimer: Timer?
    private var lastPrivacyReply: TimeInterval = 0
    private var privacyNotice: String?
    private var signalingOrigin: URL?
    var connectedToHost: Bool { receiver != nil }
    var hostID: String? { host?.pairingHostFingerprint }
    func matches(_ origin: URL) -> Bool { connectedToHost && origin == signalingOrigin }

    func controlTextDidChange(_ notification: Notification) {
        updateEntry()
    }

    private func updateEntry() {
        let raw = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // 安全输入框的预览不能在输入途中逐字显示可能的口令。
        if signalingOrigin == nil && !raw.contains(".") && !raw.contains(":") {
            entry.stringValue = Endpoint.nearbyCode(address: raw, code: code.stringValue) != nil ? "局域网 · 点“连接”查找附近设备" : "等待输入访问口令或地址"
            return
        }
        let origin = signalingOrigin ?? (try? Endpoint(raw, code: "").origin)
        let summary = origin.map { Self.signalingEntry($0) } ?? "请检查地址或链接"
        entry.stringValue = "连接地址 · \(summary)"
    }

    func prefill(_ raw: String) {
        guard !raw.isEmpty else { return }
        code.stringValue = ""
        address.stringValue = raw
        updateEntry()
        if Endpoint.looksLikeCode(raw) { begin(); return }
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
        viewer.address.stringValue = "ABC-234"
        viewer.updateEntry()
        precondition(!viewer.entry.stringValue.contains("ABC"))
        viewer.begin()
        precondition(viewer.status.stringValue.contains("正在查找") && !viewer.connect.isEnabled)
        viewer.disconnect()
        viewer.address.stringValue = ""
        viewer.code.stringValue = "ABC-234"
        viewer.begin()
        precondition(viewer.status.stringValue.contains("正在查找") && !viewer.connect.isEnabled)
        viewer.disconnect()
        viewer.prefill("123456")
        precondition(viewer.status.stringValue.contains("正在查找") && !viewer.connect.isEnabled)
        viewer.disconnect()
        viewer.address.stringValue = ""
        viewer.code.stringValue = ""
        viewer.status.stringValue = ""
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
        viewer.trust.isHidden = false
        viewer.trust.title = "✓ 可信主机 · 忘记…"
        root.layoutSubtreeIfNeeded()
        precondition(root.bounds.contains(viewer.trust.convert(viewer.trust.bounds, to: root)) && viewer.trust.target === viewer, "可信主机按钮不可见")
        viewer.trust.isHidden = true
        viewer.status.stringValue = savedStatus
        let menu = viewer.desktopActionsMenu()
        let actions = menu.items.filter { !$0.isSeparatorItem }
        precondition(actions.map(\.title) == RemoteAction.allCases.map(\.rawValue) && actions.allSatisfy { $0.target === viewer && $0.image != nil }
            && menu.items.filter(\.isSeparatorItem).count == 1, "桌面操作菜单不完整")
        let more = viewer.moreMenu().items.filter { !$0.isSeparatorItem }
        precondition(more.map(\.action) == [#selector(refresh), #selector(settings), #selector(addTab)]
            && more.allSatisfy { $0.target === viewer && $0.image != nil }, "更多菜单不完整")
        let capable = Data(#"{"platform":"macos","displays":[],"supportsPrivacyScreen":true}"#.utf8)
        viewer.host = try! JSONDecoder().decode(Host.self, from: capable)
        let privacyAction = #selector(togglePrivacy)
        precondition(viewer.moreMenu().items.first { $0.action == privacyAction }?.title == "开启主机防窥…")
        viewer.privacyNumber = 2
        viewer.privacyRequested = true
        viewer.privacyReply("privacy:on:1")
        viewer.privacyReply("privacy:on")
        precondition(!viewer.privacyConfirmed, "上一轮或无编号的回执不能确认防窥")
        viewer.privacyReply("privacy:on:2")
        viewer.privacyReply("privacy:off:1")
        precondition(viewer.privacyConfirmed && viewer.moreMenu().items.first { $0.action == privacyAction }?.title == "关闭防窥，恢复主机显示")
        viewer.privacyReply("privacy:local:2")
        viewer.privacyReply("privacy:on:2") // 过期确认不能恢复开启状态。
        precondition(!viewer.privacyConfirmed && !viewer.privacyRequested)
        viewer.endPrivacy()
        viewer.host = nil
        let buttons = viewer.bar.arrangedSubviews.compactMap { $0 as? NSButton }
        precondition(buttons.first?.action == #selector(desktopActions(_:)) && buttons.first?.title == "桌面操作"
            && buttons.first?.showsBorderOnlyWhileMouseInside == false, "浮条缺少常驻的桌面操作入口")
        precondition(buttons.compactMap(\.action) == Self.toolbarGroups.flatMap { $0.map { $0.2 } } && buttons.allSatisfy { $0.target === viewer && $0.image != nil },
            "浮条按钮或图标缺失")
        precondition(viewer.muteButton?.action == #selector(toggleMute(_:)) && viewer.fitButton?.action == #selector(toggleFit(_:)), "浮条缺少静音或铺满按钮")
        precondition(viewer.desktop.toolbar === viewer.chrome && viewer.bar.isDescendant(of: viewer.chrome.surface), "浮条外壳未接入画面")
        if let effect = viewer.chrome.surface as? NSVisualEffectView {
            precondition(effect.material == .hudWindow && effect.blendingMode == .withinWindow && effect.state == .active && effect.maskImage != nil, "浮条材质错误")
        }
        viewer.display.removeAllItems()
        viewer.display.addItems(withTitles: ["1 · 内建", "2 · 外接", "智能适配"])
        viewer.display.selectItem(at: 1)
        let screens = viewer.displayMenu()
        precondition(screens.items.map(\.title) == ["1 · 内建", "2 · 外接", "智能适配"] && screens.items[1].state == .on
            && screens.items.allSatisfy { $0.target === viewer }, "切换显示器菜单错误")
        viewer.display.removeAllItems()
        viewer.display.addItem(withTitle: "连接后选择显示器")
        viewer.address.stringValue = ""
        viewer.updateEntry()
        viewer.form.isHidden = true
        viewer.desktop.isHidden = false
        viewer.state.stringValue = "远程控制 · 系统快捷键"
        viewer.stats.stringValue = "H.265 · 2560×1440 · 120 fps · 128 ms"
        // 最小窗口 760 宽：浮条不出界，每个按钮完整可点，只允许状态文字截断。
        root.layoutSubtreeIfNeeded()
        let chrome = viewer.chrome.frame
        precondition(viewer.window.contentRect(forFrameRect: viewer.window.frame).width <= 761, "未处于最小窗口")
        precondition(viewer.desktop.bounds.insetBy(dx: 11, dy: 0).contains(chrome) && chrome.width > 300 && chrome.height >= 34, "浮条在最小窗口溢出")
        for button in buttons where !button.isHidden {
            let rect = button.convert(button.bounds, to: viewer.desktop)
            precondition(chrome.insetBy(dx: -0.5, dy: -0.5).contains(rect) && rect.width + 0.5 >= button.fittingSize.width, "浮条按钮被挤压：\(button.toolTip ?? "")")
        }
        precondition(viewer.state.frame.width > 40, "浮条状态文字被挤没")
        // 放大窗口：浮条保持居中、按内容收紧，不随窗口拉长遮挡更多画面。
        viewer.window.setContentSize(NSSize(width: 1280, height: 800))
        root.layoutSubtreeIfNeeded()
        let wide = viewer.chrome.frame
        precondition(abs(wide.midX - viewer.desktop.bounds.midX) < 1 && wide.width >= chrome.width && wide.width < 900 && abs(wide.maxY - viewer.desktop.bounds.maxY + 9) < 1,
            "浮条在大窗口位置或宽度错误")
        // 拖柄：明确把手、读屏可用，并自己接住点击，拖动不会落到画面上发往远端。
        let grip = viewer.grip
        precondition(viewer.bar.arrangedSubviews.first === grip && grip.accessibilityRole() == .handle
            && grip.accessibilityLabel()?.isEmpty == false && (grip.accessibilityCustomActions()?.count ?? 0) == 4
            && !grip.mouseDownCanMoveWindow && grip.menu?.items.first?.title == BarGrip.resetTitle, "浮条拖柄缺失或不可访问")
        let gripPoint = viewer.desktop.convert(NSPoint(x: grip.frame.midX, y: grip.frame.midY), from: grip.superview)
        precondition(viewer.desktop.hitTest(root.convert(gripPoint, from: viewer.desktop)) === grip, "拖柄未接住点击")
        func onScreen(_ r: CGRect) -> Bool { viewer.desktop.bounds.insetBy(dx: 7.5, dy: 7.5).contains(r) }
        func intact(_ c: CGRect) -> Bool {
            buttons.filter { !$0.isHidden }.allSatisfy { b in
                let r = b.convert(b.bounds, to: viewer.desktop)
                return c.insetBy(dx: -0.5, dy: -0.5).contains(r) && r.width + 0.5 >= b.fittingSize.width
            }
        }
        // 拖出左下角：夹回画面内，按钮完整，改为就近唤出。
        viewer.placeChrome(center: CGPoint(x: -400, y: -400))
        viewer.settleChrome()
        let corner = viewer.chrome.frame
        precondition(onScreen(corner) && corner.minX < 12 && corner.minY < 12 && intact(corner) && !viewer.desktop.toolbarDocked, "浮条拖出边界后未夹回画面内")
        let cornerAnchor = viewer.chromeAnchor
        for size in [viewer.window.contentMinSize, NSSize(width: 1600, height: 1000)] {
            viewer.window.setContentSize(size)
            root.layoutSubtreeIfNeeded()
            let f = viewer.chrome.frame
            precondition(onScreen(f) && intact(f) && viewer.chromeAnchor == cornerAnchor, "缩放后浮条出界、按钮被挤压或位置丢失")
        }
        // 拖到画面中部：停在松手处；缩放后保持相对位置。
        viewer.window.setContentSize(NSSize(width: 1280, height: 800))
        root.layoutSubtreeIfNeeded()
        func mouse(_ type: NSEvent.EventType, _ p: CGPoint, clicks: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: viewer.window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
        }
        viewer.resetChrome()
        let start = CGPoint(x: 40, y: 700)
        grip.mouseDown(with: mouse(.leftMouseDown, start))
        grip.mouseDragged(with: mouse(.leftMouseDragged, CGPoint(x: 41, y: 701)))
        precondition(viewer.chromeAnchor == nil, "轻微抖动不应移动浮条")
        let end = CGPoint(x: start.x + 760 - viewer.chrome.frame.midX, y: start.y + 300 - viewer.chrome.frame.midY)
        grip.mouseDragged(with: mouse(.leftMouseDragged, end))
        precondition(viewer.desktop.draggingToolbar, "拖动时禁止重新接管远端")
        grip.mouseUp(with: mouse(.leftMouseUp, end))
        precondition(!viewer.desktop.draggingToolbar, "松开后应恢复正常接管逻辑")
        let placed = viewer.chrome.frame
        precondition(abs(placed.midX - 760) < 1 && abs(placed.midY - 300) < 1, "浮条未停在拖到的位置")
        viewer.window.setContentSize(NSSize(width: 1600, height: 1000))
        root.layoutSubtreeIfNeeded()
        let scaled = viewer.chrome.frame, area = viewer.desktop.bounds
        precondition(abs(scaled.midX / area.width - 760.0 / 1280) < 0.01 && abs((area.maxY - scaled.midY) / area.height - 500.0 / 800) < 0.01
            && onScreen(scaled), "缩放后未保持相对位置")
        // 接管时浮条隐藏：移位后在浮条附近唤出，画面顶边不再误触；默认位置仍是整条顶边。
        precondition(Desktop.revealsToolbar(at: CGPoint(x: scaled.midX, y: scaled.minY - 20), toolbar: scaled, in: area, docked: false)
            && !Desktop.revealsToolbar(at: CGPoint(x: area.midX, y: area.maxY - 10), toolbar: scaled, in: area, docked: false)
            && Desktop.revealsToolbar(at: CGPoint(x: 10, y: area.maxY - 10), toolbar: .zero, in: area, docked: true), "移位后浮条无法唤出")
        // 读屏自定义操作与右键/双击复位。
        _ = grip.accessibilityCustomActions()?.first { $0.name == "移到底部居中" }?.handler?()
        let bottom = viewer.chrome.frame
        precondition(abs(bottom.midX - area.midX) < 1 && bottom.minY < 12 && onScreen(bottom), "读屏移动浮条失败")
        grip.mouseDown(with: mouse(.leftMouseDown, start, clicks: 2))
        let home = viewer.chrome.frame
        precondition(viewer.chromeAnchor == nil && viewer.desktop.toolbarDocked && abs(home.midX - area.midX) < 1
            && abs(home.maxY - area.maxY + 9) < 1, "浮条复位失败")
        viewer.window.setContentSize(viewer.window.contentMinSize)
        decodedFps = 0
        precondition(decodedRate == "0 fps")
        decodedFps = 120
        stopStream(keepPause: true)
        precondition(statsRows().first { $0.0 == "本机解码" }?.1 == "未知", "切屏后不应沿用旧连接的帧率")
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
        address.placeholderString = "六位访问口令、完整链接或 IP:端口"
        address.setAccessibilityLabel("六位访问口令、主机链接或 IP 地址和端口")
        address.delegate = self
        code.delegate = self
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
        quality.selectItem(at: 0)
        fps.addItems(withTitles: ["自动帧率", "30 fps", "60 fps", "90 fps", "120 fps"])
        codec.addItems(withTitles: ["自动编码", "H.265", "H.264"])
        form.addArrangedSubview(NSStackView(views: [caption("串流画质"), quality, fps, codec]))
        bitrate.addItems(withTitles: caps.map { $0 == 0 ? "默认码率" : "\($0) Mbps" })
        sound.state = .on
        form.addArrangedSubview(NSStackView(views: [caption("码率上限"), bitrate, sound]))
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
        desktop.addSubview(chrome)
        desktop.toolbar = chrome
        bar.orientation = .horizontal
        bar.edgeInsets = NSEdgeInsets(top: 5, left: 4, bottom: 5, right: 6)
        bar.spacing = 2
        bar.setAccessibilityElement(true)
        bar.setAccessibilityRole(.toolbar)
        bar.setAccessibilityLabel("远程控制浮条")
        bar.addArrangedSubview(grip)
        bar.setCustomSpacing(6, after: grip)
        grip.onBegin = { [weak self] in
            guard let self else { return }
            self.desktop.draggingToolbar = true
            self.desktop.releaseControl()
            self.desktop.layoutSubtreeIfNeeded()
            let f = self.chrome.frame
            self.chromeDragOrigin = CGPoint(x: f.midX, y: f.midY)
        }
        grip.onMove = { [weak self] start, now in
            guard let self, let origin = self.chromeDragOrigin else { return }
            let a = self.desktop.convert(start, from: nil), b = self.desktop.convert(now, from: nil)
            self.placeChrome(center: CGPoint(x: origin.x + b.x - a.x, y: origin.y + b.y - a.y))
            self.desktop.layoutSubtreeIfNeeded()
        }
        grip.onEnd = { [weak self] moved in
            self?.desktop.draggingToolbar = false
            self?.chromeDragOrigin = nil
            if moved { self?.settleChrome() }
        }
        grip.onReset = { [weak self] in self?.resetChrome() }
        grip.onPlace = { [weak self] spot in
            guard let self else { return }
            let b = self.desktop.bounds
            self.placeChrome(center: CGPoint(x: spot.x * b.width, y: b.maxY - spot.y * b.height))
            self.settleChrome()
        }
        let liveDot = NSImageView(image: NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 7, weight: .regular))!)
        liveDot.contentTintColor = .systemGreen
        bar.addArrangedSubview(liveDot)
        bar.setCustomSpacing(6, after: liveDot)
        state.font = .systemFont(ofSize: 12, weight: .semibold)
        stats.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        stats.textColor = .secondaryLabelColor
        // 窄窗口时先截断统计文字、再截断状态文字，按钮始终完整。
        for (label, priority) in [(state, NSLayoutConstraint.Priority(249)), (stats, .init(248))] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(priority, for: .horizontal)
            bar.addArrangedSubview(label)
        }
        bar.setCustomSpacing(8, after: state)
        bar.setCustomSpacing(10, after: stats)
        for (index, group) in Self.toolbarGroups.enumerated() {
            if index > 1 {
                let gap = NSBox()
                gap.boxType = .separator
                gap.heightAnchor.constraint(equalToConstant: 16).isActive = true
                bar.addArrangedSubview(gap)
            }
            for (symbol, help, action) in group {
                let button = Self.toolbarButton(symbol, help: help, target: self, action: action)
                if action == #selector(disconnect) { button.contentTintColor = .systemRed }
                if action == #selector(toggleFit(_:)) { fitButton = button }
                if action == #selector(toggleMute(_:)) { muteButton = button }
                bar.addArrangedSubview(button)
            }
            if index == 0, let last = bar.arrangedSubviews.last { bar.setCustomSpacing(8, after: last) }
        }
        let hug = chrome.widthAnchor.constraint(equalToConstant: 0)
        hug.priority = .init(1)
        // 位置：默认顶部居中；拖动后按比例参考框的右下角摆放，缩放和全屏时保持相对位置。
        // 必需约束把浮条夹在安全区内 8pt（全屏刘海、最小窗口都不出界）。
        desktop.addLayoutGuide(chromeGuide)
        let guideRest = [chromeGuide.widthAnchor.constraint(equalToConstant: 0), chromeGuide.heightAnchor.constraint(equalToConstant: 0)]
        guideRest.forEach { $0.priority = .init(1) }
        chromeDefault = [chrome.centerXAnchor.constraint(equalTo: desktop.centerXAnchor), chrome.topAnchor.constraint(equalTo: desktop.topAnchor, constant: 9)]
        chromeDefault.forEach { $0.priority = Self.chromePositionPriority }
        let safe = desktop.safeAreaLayoutGuide
        NSLayoutConstraint.activate(guideRest + chromeDefault + [
            form.centerXAnchor.constraint(equalTo: root.centerXAnchor), form.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            chromeGuide.leadingAnchor.constraint(equalTo: desktop.leadingAnchor), chromeGuide.topAnchor.constraint(equalTo: desktop.topAnchor),
            chrome.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 8),
            chrome.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -8),
            chrome.topAnchor.constraint(greaterThanOrEqualTo: safe.topAnchor, constant: 8),
            chrome.bottomAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor, constant: -8),
            chrome.widthAnchor.constraint(lessThanOrEqualTo: desktop.widthAnchor, constant: -24), hug])
        desktop.captureChanged = { [weak self] text in
            self?.state.stringValue = text
            if text.hasPrefix("本机") { self?.chrome.isHidden = false }
        }
    }

    // MARK: 浮条位置

    /// 把浮条中心放到画面坐标 center；超出部分由必需约束夹回画面内。
    func placeChrome(center: CGPoint) {
        let b = desktop.bounds
        guard b.width > 0, b.height > 0 else { return }
        chromeAnchor = CGPoint(x: center.x / b.width, y: (b.maxY - center.y) / b.height)
        applyChromeAnchor()
    }

    /// 按实际（已夹紧）位置记下相对比例，之后缩放、全屏都按这个比例摆放。
    func settleChrome() {
        guard chromeAnchor != nil else { return }
        desktop.layoutSubtreeIfNeeded()
        let f = chrome.frame
        placeChrome(center: CGPoint(x: f.midX, y: f.midY))
        desktop.layoutSubtreeIfNeeded()
    }

    func resetChrome() {
        chromeAnchor = nil
        applyChromeAnchor()
        desktop.layoutSubtreeIfNeeded()
    }

    private func applyChromeAnchor() {
        NSLayoutConstraint.deactivate(chromeDefault + chromePlaced)
        chromePlaced = []
        if let a = chromeAnchor {
            // 比例为 0 的乘数不合法，取极小值；贴边由夹边约束兜底。
            let fx = min(max(a.x, 0.001), 1), fy = min(max(a.y, 0.001), 1)
            let x = chrome.centerXAnchor.constraint(equalTo: chromeGuide.trailingAnchor)
            let y = chrome.centerYAnchor.constraint(equalTo: chromeGuide.bottomAnchor)
            x.priority = Self.chromePositionPriority
            y.priority = Self.chromePositionPriority
            chromePlaced = [chromeGuide.widthAnchor.constraint(equalTo: desktop.widthAnchor, multiplier: fx),
                            chromeGuide.heightAnchor.constraint(equalTo: desktop.heightAnchor, multiplier: fy), x, y]
            NSLayoutConstraint.activate(chromePlaced)
        } else {
            NSLayoutConstraint.activate(chromeDefault)
        }
        desktop.toolbarDocked = chromeAnchor == nil
        chrome.isHidden = false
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
        alert.informativeText = "画质、帧率、编码或声音变化时只重连当前桌面；只改键鼠输入选项会立即生效，不中断画面。普通显示器仅在本机缩放。选择虚拟屏适配会改变主机显示设置。"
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
            self.confirmFitIfNeeded(choices[0].indexOfSelectedItem) { [weak self, weak peer] in
                guard let self, let peer, self.receiver === peer, peer.ready else { return }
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
    }

    // 仅保存本次改动，避免旧窗口覆盖其他窗口刚更新的偏好。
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

    // 与连接表单共用显示器列表，选中其他项后只重连当前窗口。
    func displayMenu() -> NSMenu {
        let menu = NSMenu(title: "切换显示器")
        for (i, title) in display.itemTitles.enumerated() {
            let item = NSMenuItem(title: title, action: #selector(pickDisplay(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = i == display.indexOfSelectedItem ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private func popUp(_ menu: NSMenu, below sender: NSView) {
        let button = sender.convert(sender.bounds, to: desktop)
        let below = button.minY - 6
        let y = below >= menu.size.height ? below : min(desktop.bounds.maxY, button.maxY + 6 + menu.size.height)
        menu.popUp(positioning: nil, at: NSPoint(x: button.minX, y: y), in: desktop)
    }

    @objc private func switchDisplay(_ sender: NSButton) {
        guard receiver?.ready == true, display.numberOfItems > 1 else { return }
        popUp(displayMenu(), below: sender)
    }

    private static func menuItem(_ title: String, symbol: String, action: Selector, target: AnyObject) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = target
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return item
    }

    // 低频操作：刷新、连接设置、新建标签页。
    func moreMenu() -> NSMenu {
        let menu = NSMenu(title: "更多")
        menu.addItem(Self.menuItem("刷新画面", symbol: "arrow.clockwise", action: #selector(refresh), target: self))
        menu.addItem(Self.menuItem("连接设置…", symbol: "slider.horizontal.3", action: #selector(settings), target: self))
        if host?.supportsPrivacyScreen == true {
            let title = privacyRequested ? (privacyConfirmed ? "关闭防窥，恢复主机显示" : "取消防窥请求") : "开启主机防窥…"
            menu.addItem(Self.menuItem(title, symbol: privacyRequested ? "eye" : "eye.slash", action: #selector(togglePrivacy), target: self))
        }
        menu.addItem(.separator())
        menu.addItem(Self.menuItem("新建标签页", symbol: "plus.rectangle.on.rectangle", action: #selector(addTab), target: self))
        return menu
    }

    @objc private func togglePrivacy() {
        guard let peer = receiver, peer.ready, window.attachedSheet == nil else { return }
        if privacyRequested { endPrivacy(); return }
        desktop.releaseControl()
        let alert = NSAlert()
        alert.messageText = "遮住被控 Mac 的本机屏幕？"
        alert.informativeText = "防窥不锁定系统，也不禁用本机键鼠。切屏重连、断开或主机按 ⌃⌥⌘P 时会恢复显示。部分系统界面和光标可能仍可见。请先确认主机已允许远程防窥。"
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        alert.addButton(withTitle: "开启防窥").keyEquivalent = ""
        alert.beginSheetModal(for: window) { [weak self, weak peer] result in
            guard result == .alertSecondButtonReturn, let self, let peer, self.receiver === peer, peer.ready else { return }
            self.privacyNumber += 1
            let number = self.privacyNumber
            self.privacyRequested = true
            self.privacyNotice = "防窥等待确认"
            self.lastPrivacyReply = ProcessInfo.processInfo.systemUptime
            self.renderStats()
            guard peer.sendPrivacy("privacy:on:\(number)") else { self.endPrivacy("防窥请求未送达"); return }
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self, weak peer] _ in
                Task { @MainActor [weak self, weak peer] in
                    guard let self, let peer, self.receiver === peer, self.privacyRequested, self.privacyNumber == number else { return }
                    if ProcessInfo.processInfo.systemUptime - self.lastPrivacyReply > 7 {
                        self.endPrivacy("防窥未确认，已请求恢复")
                    } else if self.privacyConfirmed { peer.sendPrivacy("privacy:ping:\(number)") }
                }
            }
            self.privacyTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func endPrivacy(_ notice: String? = nil) {
        if privacyRequested { receiver?.sendPrivacy("privacy:off:\(privacyNumber)") }
        privacyTimer?.invalidate()
        privacyTimer = nil
        privacyRequested = false
        privacyConfirmed = false
        privacyNotice = notice
        renderStats()
    }

    private func privacyReply(_ text: String) {
        let suffix = ":\(privacyNumber)"
        guard privacyRequested, text.hasSuffix(suffix) else { return }
        switch text.dropLast(suffix.count) {
        case "privacy:on":
            lastPrivacyReply = ProcessInfo.processInfo.systemUptime
            privacyConfirmed = true
            privacyNotice = "主机防窥中"
            renderStats()
        case "privacy:denied": endPrivacy("请先在被控 Mac 菜单栏允许远程防窥")
        case "privacy:busy": endPrivacy("防窥需要单个已出画的连接")
        case "privacy:failed": endPrivacy("无法开启防窥，主机未遮挡")
        case "privacy:local", "privacy:expired", "privacy:off": endPrivacy("主机已恢复显示")
        default: break
        }
    }

    @objc private func moreActions(_ sender: NSButton) { popUp(moreMenu(), below: sender) }

    private func confirmFitIfNeeded(_ index: Int, apply: @escaping () -> Void) {
        guard let host, host.platform == "macos", index == host.displays.count, !fitConfirmed else { apply(); return }
        guard let api else { return }
        // 「连接设置」的 sheet 完全收起后再呈现确认框，不提前中断当前桌面。
        DispatchQueue.main.async { [weak self, weak api, weak peer = receiver] in
            guard let self, let api, self.api === api, self.receiver === peer, self.window.attachedSheet == nil else { return }
            self.presentFitConfirmation(host, api: api, apply: apply)
        }
    }

    private func presentFitConfirmation(_ host: Host, api: HostAPI, apply: @escaping () -> Void) {
        desktop.releaseControl()
        let alert = NSAlert()
        alert.messageText = "要在主机上使用虚拟显示器吗？"
        switch host.fit {
        case .temporary:
            alert.informativeText = "主机会临时增加一块屏幕，可能改变外接显示器排列。最后一个使用它的连接断开后会自动移除。"
        case .saved:
            alert.informativeText = "已有虚拟屏的分辨率将随窗口调整，可能影响其他使用者。断开后仍保留这块屏幕。"
        case .legacy:
            alert.informativeText = "旧版主机会永久保存虚拟屏，可能改变外接显示器排列。若只想缩放画面，请取消并选择物理屏。"
        }
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        alert.addButton(withTitle: "使用虚拟屏")
        alert.beginSheetModal(for: window) { [weak self, weak api, weak peer = receiver] result in
            guard let self, let api, self.api === api, self.receiver === peer else { return }
            guard result == .alertSecondButtonReturn else { self.scheduleResize(); return }
            self.fitConfirmed = true
            apply()
        }
    }

    @objc private func pickDisplay(_ item: NSMenuItem) {
        guard item.tag != display.indexOfSelectedItem,
              (0..<display.numberOfItems).contains(item.tag) else { return }
        guard let peer = receiver, peer.ready else { return }
        confirmFitIfNeeded(item.tag) { [weak self, weak peer] in
            guard let self, let peer, self.receiver === peer, peer.ready else { return }
            self.display.selectItem(at: item.tag)
            self.refresh()
        }
    }

    // 均为 macOS 13 自带的 SF Symbols。
    private static func symbol(_ action: RemoteAction) -> String {
        switch action {
        case .previousSpace: return "arrow.left.square"
        case .nextSpace: return "arrow.right.square"
        case .missionControl: return "rectangle.3.group"
        case .appWindows: return "macwindow.on.rectangle"
        case .showDesktop: return "menubar.dock.rectangle"
        }
    }

    // 两组：切换桌面 | 窗口总览。
    private func desktopActionsMenu() -> NSMenu {
        let menu = NSMenu(title: "桌面操作")
        for action in RemoteAction.allCases {
            if action == .missionControl { menu.addItem(.separator()) }
            let item = Self.menuItem(action.rawValue, symbol: Self.symbol(action), action: #selector(sendRemoteAction(_:)), target: self)
            item.representedObject = action.rawValue
            menu.addItem(item)
        }
        return menu
    }

    @objc private func desktopActions(_ sender: NSButton) {
        guard receiver?.ready == true else { return }
        popUp(desktopActionsMenu(), below: sender)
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
            ("到达抖动", link?.jitterMs.map { String(format: "%.1f ms", $0) } ?? unknown),
            ("主机采集", hostStats?.captureFPS.map { "\($0) fps" } ?? unknown),
            ("主机编码", hostStats?.encodedFPS.map { "\($0) fps" } ?? unknown),
            ("编码耗时", hostStats?.encodeMs.map { String(format: "%.1f ms", $0) } ?? unknown),
            ("本机解码", decodedRate),
            ("画面尺寸", desktop.resolution),
            ("视频编码", streamCodec),
        ]
    }

    private func renderStats() {
        let rtt = link?.rttMs.map { " · \($0) ms" } ?? ""
        stats.stringValue = (privacyNotice.map { $0 + " · " } ?? "") + "\(streamCodec) · \(desktop.resolution) · \(decodedRate)\(rtt)"
        stats.toolTip = privacyNotice
        guard statsPopover.isShown else { return }
        for (label, row) in zip(statsValues, statsRows()) { label.stringValue = row.1 }
        statsNote.stringValue = link?.path == "Tailscale 隧道" && hostStats?.tailscale == nil
            ? "媒体经过 Tailscale，无法判断底层是直连还是 DERP 中继。"
            : "每秒刷新，重连后重新采样。不显示真实 IP 和设备域名。"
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
        statsPopover.delegate = self
        statsPopover.behavior = .transient
        let above = chrome.frame.midY < desktop.bounds.midY
        statsPopover.show(relativeTo: sender.bounds, of: sender, preferredEdge: above != sender.isFlipped ? .maxY : .minY)
        renderStats()
        sampleHostStats()
    }

    func popoverDidClose(_ notification: Notification) {
        hostPoll.cancel()
        hostStats = nil
    }

    private func sampleHostStats() {
        guard statsPopover.isShown, let api, let id = sessionID else { return }
        let previous = hostStats
        hostPoll.sample({ await api.hostStats(id, previous: previous) }) { [weak self] result in
            guard let self, self.statsPopover.isShown, self.sessionID == id else { return }
            self.hostStats = result
            self.renderStats()
        }
    }

    @objc private func releaseKeys() { desktop.releaseControl(pause: true) }
    @objc private func fullScreen() { window.toggleFullScreen(nil) }
    @objc private func toggleMute(_ sender: Any?) {
        guard let receiver else { return }
        receiver.muted.toggle()
        updateMuteButton()
    }

    private func updateMuteButton() {
        guard let button = muteButton else { return }
        let muted = receiver?.muted == true
        let help = muted ? "取消静音" : "静音主机声音"
        button.image = NSImage(systemSymbolName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", accessibilityDescription: help)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        button.toolTip = help
        button.setAccessibilityLabel(help)
        // 本次连接未请求声音时不显示，避免点了没反应。
        button.isHidden = sound.state != .on
    }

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
    func windowDidResignKey(_ notification: Notification) {
        grip.finishDrag()
        desktop.releaseControl()
    }
    func releaseFocus() { desktop.releaseControl() }
    func windowWillClose(_ notification: Notification) {
        disconnect()
        owner?.closed(self)
    }
    @objc private func addTab() { owner?.newTab() }
    @objc func newWindowForTab(_ sender: Any?) { owner?.newTab() }

    private func stopStream(keepPause: Bool = false) {
        grip.finishDrag()
        if privacyRequested || privacyNotice != nil { endPrivacy() }
        resize?.invalidate()
        watchdog?.invalidate()
        counter?.invalidate()
        decodedFps = nil
        linkPoll.cancel()
        hostPoll.cancel()
        clipboard?.stop()
        clipboard = nil
        statsPopover.performClose(nil)
        link = nil
        hostStats = nil
        receiver?.stopRendering()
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
        fitConfirmed = false
        fitStarted = false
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
        connect.title = "连接"
        cancel.isHidden = true
        cancel.title = "取消"
        cancel.action = #selector(disconnect)
        pairingTask?.cancel()
        trust.isHidden = true
    }

    @objc private func changeHost() { disconnect(); reset(); status.stringValue = "请输入新的主机链接。" }

    @objc private func begin() {
        guard connect.isEnabled else { return }
        if smart && !fitConfirmed {
            confirmFitIfNeeded(display.indexOfSelectedItem) { [weak self] in self?.begin() }
            return
        }
        if !smart { fitConfirmed = false; fitStarted = false }
        let nearbyCode = host == nil ? Endpoint.nearbyCode(address: address.stringValue, code: code.stringValue) : nil
        if nearbyCode != nil {
            address.isEnabled = false
            code.isEnabled = false
        }
        connect.isEnabled = false
        display.isEnabled = false
        cancel.isHidden = false
        cancel.action = #selector(disconnect)
        cancel.title = "取消"
        status.stringValue = nearbyCode != nil ? "正在查找局域网内的 Mac…" : "正在连接…"
        task = Task {
            do {
                try Task.checkCancellation()
                if let host, let api {
                    await retirement?.value
                    try Task.checkCancellation()
                    retirement = nil
                    try await stream(host: host, api: api)
                } else {
                    let link: Endpoint
                    if let nearbyCode {
                        let selected: String?
                        do { selected = try await owner?.chooseNearby(window) }
                        catch { throw ViewerError(error.localizedDescription) }
                        try Task.checkCancellation()
                        guard let selected else { throw ViewerError("未选择设备。点“连接”可重新查找。") }
                        link = try Endpoint(selected, code: nearbyCode)
                        status.stringValue = "正在连接…"
                    } else {
                        link = try Endpoint(address.stringValue, code: code.stringValue)
                    }
                    address.isEnabled = false
                    code.isEnabled = false
                    address.stringValue = link.origin.absoluteString
                    code.stringValue = ""
                    signalingOrigin = link.origin
                    updateEntry()
                    let service = HostAPI(link.origin)
                    let remote = try await service.load(link.token)
                    try Task.checkCancellation()
                    window.title = remote.name?.isEmpty == false ? remote.name! : (link.origin.host ?? "CC 远程")
                    host = remote
                    api = service
                    display.removeAllItems()
                    for (i, screen) in remote.displays.enumerated() {
                        display.addItem(withTitle: "\(i + 1) · \(screen.name)   \(screen.pixelWidth)×\(screen.pixelHeight)\(screen.degradedNote ?? "")")
                    }
                    guard let initial = remote.defaultDisplayIndex else { throw ViewerError("主机没有可用显示器。") }
                    if remote.platform == "macos" {
                        display.addItem(withTitle: remote.fit == .temporary ? "临时虚拟屏 · 随窗口适配…" : "虚拟屏 · 随窗口适配…")
                    }
                    display.selectItem(at: initial)
                    display.isEnabled = true
                    connect.isEnabled = true
                    connect.title = "连接桌面"
                    cancel.title = "更换主机"
                    cancel.action = #selector(changeHost)
                    status.stringValue = remote.accessibility == false ? "主机未授权辅助功能，可能只能观看。" : "选择物理屏仅在本机缩放，不改变主机排列。"
                    updateTrust()
                    // 首次读取后直接用主显示器和默认参数连接，不再停在参数表单；显示器等可在浮条里切换。失败时表单保留供调整。
                    connect.isEnabled = false
                    cancel.title = "取消"
                    cancel.action = #selector(disconnect)
                    try await stream(host: remote, api: service)
                }
            } catch {
                guard !Task.isCancelled else { return }
                disconnect()
                status.stringValue = (error as? ViewerError)?.message ?? "连接失败，请检查主机、网络和编码设置。"
            }
        }
    }

    private func stream(host: Host, api: HostAPI) async throws {
        if let id = host.pairingHostFingerprint, owner?.isControlledBy(id) == true {
            throw ViewerError(Self.reverseControl(host.name))
        }
        let target: Display
        let codecChoice = codec.indexOfSelectedItem
        let qualityChoice = quality.indexOfSelectedItem
        let bitrateCap = caps[bitrate.indexOfSelectedItem]
        let audio = sound.state == .on
        let selectedRate = [0, 30, 60, 90, 120][fps.indexOfSelectedItem]
        if smart {
            guard fitConfirmed else { throw ViewerError("请确认是否使用虚拟显示器。") }
            let size = desktop.bounds.size
            let factor = min(4096 / max(size.width, size.height), max(1, 640 / size.width, 600 / size.height))
            var body: [String: Any] = ["width": Int((size.width * factor).rounded()), "height": Int((size.height * factor).rounded()), "hiDPI": true, "refreshRate": max(60, selectedRate)]
            if host.fit == .temporary { body["resizeOnly"] = fitStarted }
            let data = try await api.request(host.fit.rawValue, body)
            target = try JSONDecoder().decode(Display.self, from: data)
            guard target.isVirtual == true, target.usable else { throw ViewerError("主机未能创建虚拟屏。") }
            try Task.checkCancellation()
            if selectedRate > 60 && (target.refreshRate ?? 0) < Double(selectedRate) - 0.5 {
                throw ViewerError("主机未确认高刷新率，请更新 CC 远程主机或改选 60 fps。")
            }
            fitStarted = true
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
        desktop.input.inputFeatures = api.inputFeatures
        desktop.input.send = { [weak peer] data, hover in peer?.send(data, hover: hover) }
        peer.display(on: desktop)
        peer.onFailure = { [weak self] error in self?.failed(error) }
        peer.onCursor = { [weak self] name in self?.desktop.remoteCursor = name }
        peer.onPrivacy = { [weak self, weak peer] reply in
            guard let self, let peer, self.receiver === peer else { return }
            self.privacyReply(reply)
        }
        let localIP = signalingOrigin?.scheme == "http" ? owner?.lanInterfaceIP(signalingOrigin?.host ?? "") : nil
        let sdp = try await peer.offer(codec: preferred, audio: audio, lanInterfaceIP: localIP)
        try Task.checkCancellation()
        var request: [String: Any] = ["displayID": target.id, "sdp": sdp, "fps": rate, "showCursor": false,
            "audio": audio, "clientId": api.clientID, "preferredCodec": preferred]
        if bitrateCap > 0 { request["maxBitrateMbps"] = bitrateCap }
        if let id = owner?.localHostID() { request["controllerHost"] = id }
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
    static func reverseControl(_ name: String?) -> String {
        "「\(name?.isEmpty == false ? name! : "对方")」正在控制这台 Mac，不能再反过来控制它，否则画面会无限嵌套。请先在对方断开。"
    }
    private func connected(_ actual: String) {
        watchdog?.invalidate()
        form.isHidden = true
        desktop.isHidden = false
        chrome.isHidden = false
        stats.stringValue = actual
        streamCodec = actual
        link = nil
        updateMuteButton()
        clipboard = api.map { ClipboardSync(api: $0) }
        desktop.controlChanged = { [weak self] on in
            guard let self, let clipboard = self.clipboard else { return }
            let enabled = self.clipboardBox.state == .on
            if on { clipboard.push(enabled: enabled) } else if enabled { clipboard.pull() }
        }
        applyInputPreferences()
        desktop.layoutSubtreeIfNeeded()
        desktop.start()
        lastSample = ProcessInfo.processInfo.systemUptime
        _ = receiver?.takeFrameCount()
        counter = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak peer = receiver] _ in
            Task { @MainActor [weak self, weak peer] in
                guard let self, let peer, self.receiver === peer else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let rate = Double(peer.takeFrameCount()) / max(0.01, now - self.lastSample)
                self.lastSample = now
                self.decodedFps = Int(rate.rounded())
                self.renderStats()
                // 信令 HTTP 变慢时，不阻塞解码帧率和 WebRTC 的独立采样。
                let previous = self.link
                self.linkPoll.sample({ await peer.linkStats(previous: previous) }) { [weak self] result in
                    guard let self, peer === self.receiver else { return }
                    self.link = result
                    self.renderStats()
                }
                self.sampleHostStats()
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

// 浮条外壳。macOS 26 起用系统液态玻璃；更早版本用 HUD 材质毛玻璃，只在本窗口内取样。
// 两者都由系统处理「降低透明度」（自动变为不透明底板），无需自行判断。
// 远程画面明暗不定，固定深色外观让文字和图标在任何底色上保持一致对比度。
@MainActor final class FloatingBar: NSView {
    static let radius: CGFloat = 12
    let surface: NSView

    init(content: NSView) {
        content.translatesAutoresizingMaskIntoConstraints = false
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = Self.radius
            // 轻微压暗，保证白字在纯白远程画面上依然清晰。
            glass.tintColor = NSColor(white: 0, alpha: 0.28)
            glass.contentView = content
            surface = glass
        } else {
            surface = Self.material(content)
        }
        #else
        surface = Self.material(content)
        #endif
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        surface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surface)
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: leadingAnchor), surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.topAnchor.constraint(equalTo: topAnchor), surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: surface.leadingAnchor), content.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            content.topAnchor.constraint(equalTo: surface.topAnchor), content.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
        ])
        guard surface is NSVisualEffectView else { return }
        // 液态玻璃自带描边和投影；旧材质补一圈细描边和柔和投影，把浮条从远程画面中分离出来。
        layer?.cornerRadius = Self.radius
        layer?.cornerCurve = .continuous
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.3
        layer?.shadowRadius = 8
        layer?.shadowOffset = CGSize(width: 0, height: -2)
        updateBorder()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(updateBorder),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func material(_ content: NSView) -> NSVisualEffectView {
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .withinWindow
        // 窗口失焦时保持同样观感，避免浮条忽明忽暗。
        effect.state = .active
        let r = radius
        let mask = NSImage(size: NSSize(width: r * 2 + 1, height: r * 2 + 1), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        mask.resizingMode = .stretch
        effect.maskImage = mask
        effect.addSubview(content)
        return effect
    }

    // 「增强对比度」打开时加粗描边。
    @objc private func updateBorder() {
        let strong = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        layer?.borderWidth = strong ? 1 : 0.5
        layer?.borderColor = NSColor(white: 1, alpha: strong ? 0.55 : 0.14).cgColor
    }

    override func layout() {
        super.layout()
        // 固定投影路径，免去每帧按透明度计算阴影的离屏渲染。
        if surface is NSVisualEffectView {
            layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: Self.radius, cornerHeight: Self.radius, transform: nil)
        }
    }
}

/// 浮条拖柄：拖动移位，双击或右键菜单复位到顶部居中；读屏用户可用自定义操作移动。
/// 按下后在本视图内自行追踪鼠标，按下、拖动、松开都不会到达远程画面。
@MainActor final class BarGrip: NSView {
    static let resetTitle = "复位到顶部居中"
    var onBegin: (() -> Void)?
    /// 窗口坐标：按下点、当前点。
    var onMove: ((NSPoint, NSPoint) -> Void)?
    var onEnd: ((Bool) -> Void)?
    var onReset: (() -> Void)?
    /// 按比例放置：x 从左、y 从上，取值 0…1。
    var onPlace: ((CGPoint) -> Void)?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView(image: NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold)) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setAccessibilityElement(false)
        addSubview(icon)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 16), heightAnchor.constraint(equalToConstant: 26),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        toolTip = "拖动可移动浮条 · 双击\(Self.resetTitle)"
        let menu = NSMenu(title: "浮条")
        menu.addItem(withTitle: Self.resetTitle, action: #selector(resetFromMenu), keyEquivalent: "").target = self
        self.menu = menu
        setAccessibilityElement(true)
        setAccessibilityRole(.handle)
        setAccessibilityLabel("移动浮条")
        setAccessibilityHelp("拖动可把浮条放到画面任意位置，双击复位到顶部居中。")
        let spots: [(String, CGPoint?)] = [(Self.resetTitle, nil), ("移到底部居中", CGPoint(x: 0.5, y: 1)),
                                           ("移到左上角", CGPoint(x: 0, y: 0)), ("移到右上角", CGPoint(x: 1, y: 0))]
        setAccessibilityCustomActions(spots.map { name, spot in
            NSAccessibilityCustomAction(name: name) { [weak self] in
                if let spot { self?.onPlace?(spot) } else { self?.onReset?() }
                return true
            }
        })
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // 图标子视图不单独接收点击，整块都是把手。
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    @objc private func resetFromMenu() { onReset?() }

    private var start: NSPoint?
    private var moved = false

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 { onReset?(); return }
        start = event.locationInWindow
        moved = false
        onBegin?()
        if window?.isVisible == true { NSCursor.closedHand.set() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let p = event.locationInWindow
        guard moved || hypot(p.x - start.x, p.y - start.y) >= 3 else { return }
        moved = true
        onMove?(start, p)
    }

    override func mouseUp(with event: NSEvent) { finishDrag() }

    func finishDrag() {
        guard start != nil else { return }
        start = nil
        onEnd?(moved)
        if window?.isVisible == true { NSCursor.openHand.set() }
    }
}
