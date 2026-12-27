import AppKit
import AVFoundation
import VideoToolbox

@MainActor public final class Viewer: NSObject {
    private var sessions = [SessionWindow]()
    public override init() { super.init() }
    public var lanInterfaceIP: (String) -> UInt32? = { _ in nil }
    public var chooseNearby: @MainActor (NSWindow) async throws -> String? = { _ in nil }
    // 一体版由主机侧注入，用于防止两台 Mac 互相控制形成画面无限嵌套。
    public var localHostID: () -> String? = { nil }
    public var isControlledBy: (String) -> Bool = { _ in false }
    /// 一体版由主机侧注入：断开后回到主面板。
    public var showHome: (() -> Void)?
    public func isViewing(hostID: String) -> Bool { sessions.contains { $0.connectedToHost && $0.hostID == hostID } }

    public func open(_ text: String) {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        let link = try? Endpoint(raw, code: ""), same = link.flatMap { HostBook.host($0.origin.absoluteString) }?.used ?? []
        if let link, let existing = sessions.first(where: { $0.target == link.origin || same.contains($0.target?.absoluteString ?? "") }) {
            existing.window.makeKeyAndOrderFront(nil)
            if existing.idle { existing.prefill(raw) }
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
    /// 正在自动重连也算，免得这时自动更新重启应用。
    public var isConnected: Bool { sessions.contains { $0.connectedToHost || $0.reconnecting } }
    /// 关掉一个远程窗口后，没有别的远程窗口时才回主面板。
    func goHome() { if sessions.isEmpty { showHome?() } }

    public static func checkLayout() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        HostBook.checkForTesting()
        #if CC_TAILRTC_VIEWER
        NativeAudio.checkCatching()
        #endif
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
    private let caps = HostSettings.caps
    private let stage = StageView()
    private var tip: PairTip?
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
    // 低于状态文字的抗压缩（251）：夹边时只平移浮条，不挤压文字和按钮。
    private static let chromePositionPriority = NSLayoutConstraint.Priority(200)
    // A pasted link can itself contain a credential. Preview only its parsed origin.
    private let address = NSSecureTextField(), code = NSSecureTextField()
    private let entry = NSTextField(labelWithString: "等待输入访问口令或地址")
    private let display = NSPopUpButton(), quality = NSPopUpButton(), fps = NSPopUpButton(), codec = NSPopUpButton()
    private let sound = NSButton(checkboxWithTitle: "播放主机声音", target: nil, action: nil)
    private let systemKeys = NSButton(checkboxWithTitle: "接管系统快捷键（需辅助功能权限）", target: nil, action: nil)
    private let gestures = NSButton(checkboxWithTitle: "转发双指手势", target: nil, action: nil)
    private let autoCapture = NSButton(checkboxWithTitle: "鼠标移入画面自动接管", target: nil, action: nil)
    private let clipboardBox = NSButton(checkboxWithTitle: "同步剪贴板", target: nil, action: nil)
    private var clipboard: ClipboardSync?
    private lazy var mic = Microphone()
    private var micOn = false, micStop: Timer?

    private static let inputHint = "切换远程桌面、打开调度中心或显示桌面，请点浮条「桌面操作」。三指和四指手势留给本机。按 ⌃⌥Esc 可释放键鼠。"
    private let status = NSTextField(wrappingLabelWithString: "点“连接”后，可在浮条调整显示器和画质。拖动左侧把手可移动浮条。")
    private let state = NSTextField(labelWithString: "本机控制")
    private lazy var net = Self.toolbarButton("circle.fill", help: "网络详情", target: self, action: #selector(showStats(_:)))
    private lazy var connect = NSButton(title: "连接", target: self, action: #selector(begin))
    private weak var muteButton: NSButton?, micButton: NSButton?, qualityButton: NSButton?

    // 按用途分组，组间用分隔线：桌面、显示器和画质 | 会话 | 断开。网络状态在最前面，单独放。
    // 释放键鼠、裁剪铺满、刷新、配对、连接设置、新建标签页收进「更多」，减少浮条对远程画面的遮挡。
    private static let toolbarGroups: [[(String, String, Selector)]] = [
        [("rectangle.3.group", "桌面操作", #selector(desktopActions(_:))),
         ("display", "显示器", #selector(switchDisplay(_:))),
         ("slider.horizontal.3", "画质", #selector(switchQuality(_:)))],
        [("speaker.wave.2.fill", "静音主机声音", #selector(toggleMute(_:))),
         ("mic.slash.fill", "把麦克风传给对方", #selector(toggleMic(_:))),
         ("arrow.up.left.and.arrow.down.right", "全屏", #selector(fullScreen)),
         ("ellipsis", "更多", #selector(moreActions(_:)))],
        [("xmark", "断开", #selector(leave))],
    ]
    private static let menuButtons: Set<Selector> = [#selector(desktopActions(_:)), #selector(switchDisplay(_:)), #selector(switchQuality(_:)), #selector(moreActions(_:))]
    private static let tooltips: [Selector: String] = [
        #selector(desktopActions(_:)): "切换远程桌面、打开调度中心、应用窗口或显示桌面",
        #selector(switchDisplay(_:)): "切换显示器", #selector(switchQuality(_:)): "切换画质", #selector(leave): "断开连接",
    ]

    private static func toolbarButton(_ symbol: String, help: String, target: AnyObject, action: Selector) -> NSButton {
        let status = action == #selector(showStats(_:))
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)?
            .withSymbolConfiguration(.init(pointSize: status ? 8 : 13, weight: .medium))
        let button = NSButton(image: image ?? NSImage(), target: target, action: action)
        button.bezelStyle = .accessoryBarAction
        button.showsBorderOnlyWhileMouseInside = true
        if menuButtons.contains(action) { button.setAccessibilityRole(.menuButton) }
        // 常用项带文字，其余只有图标。
        if status || tooltips[action] != nil {
            button.title = help
            button.font = .systemFont(ofSize: 12, weight: status ? .semibold : .medium)
            button.imagePosition = action == #selector(leave) ? .noImage : .imageLeading
            button.imageHugsTitle = true
        } else {
            button.imagePosition = .imageOnly
            button.widthAnchor.constraint(equalToConstant: 30).isActive = true
        }
        button.contentTintColor = .labelColor
        button.toolTip = tooltips[action] ?? help
        button.setAccessibilityLabel(help)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return button
    }
    private lazy var cancel = NSButton(title: "取消", target: self, action: #selector(disconnect))
    private lazy var trust = NSButton(title: "记住这台电脑…", target: self, action: #selector(toggleTrust))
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

    private var signalingOrigin: URL?
    private var book: String?              // 这台主机在记录里的地址。自动选的地址没连上过，还不在记录里
    private var blocked: [String: Date] = [:] // 自动选过但不行的地址，5 分钟内不再自动选
    private var lanTask: Task<Void, Never>?
    private var moving = false             // 正在和局域网地址协商，画面还在旧线路上
    private var lostWhileMoving = false
    private var movedTo: URL?              // 自动换过去、还没出画面的地址
    var connectedToHost: Bool { receiver != nil }
    var hostID: String? { host?.pairingHostFingerprint }
    /// 这个窗口对应的主机。断开或没连上后仍保留，从主面板再连时沿用同一个窗口。
    private(set) var target: URL?
    var reconnecting: Bool { lostAt != nil }
    var idle: Bool { receiver == nil && lostAt == nil && connect.isEnabled }
    private var targetName = "主机"
    private var fromHome = false // 从主面板打开，取消或断开后回主面板
    private var edited = false   // 连接前在表单里改过选项，以表单为准
    private var chosenDisplay: String?
    private var live = false     // 当前会话已出过画面
    private var lostAt: Date?    // 正在自动重连时，是第一次断开的时间
    private var attempt = 0
    private var mySessions = Set<String>() // 这个窗口用过的会话，用来认出占着主机的是不是别人

    // MARK: 每台主机的设置

    private static let qualities: [HostSettings.Quality] = [.sharp, .balanced, .smooth]
    private var currentSettings: HostSettings {
        var s = HostSettings()
        s.quality = Self.qualities[quality.indexOfSelectedItem]
        s.fps = HostSettings.rates[fps.indexOfSelectedItem]
        s.codec = HostSettings.codecs[codec.indexOfSelectedItem]
        s.bitrate = caps[bitrate.indexOfSelectedItem]
        s.sound = sound.state == .on
        s.displayID = chosenDisplay
        return s
    }

    private func apply(_ s: HostSettings) {
        quality.selectItem(at: Self.qualities.firstIndex(of: s.quality) ?? 1)
        fps.selectItem(at: HostSettings.rates.firstIndex(of: s.fps) ?? 0)
        codec.selectItem(at: HostSettings.codecs.firstIndex(of: s.codec) ?? 0)
        bitrate.selectItem(at: caps.firstIndex(of: s.bitrate) ?? 0)
        sound.state = s.sound ? .on : .off
        chosenDisplay = s.displayID
        updateQualityButton()
    }

    /// 只改过设置、没连过的主机还没有名称，用地址代替。
    private static func name(_ known: KnownHost?, _ origin: URL) -> String {
        if let name = known?.name, !name.isEmpty { return name }
        return origin.host ?? "主机"
    }

    private func remember() {
        updateQualityButton()
        guard let book else { return }
        HostBook.update(book) { $0.settings = currentSettings }
    }

    @objc private func optionChanged(_ sender: Any?) {
        if sender as? NSPopUpButton === display { noteDisplay() }
        if signalingOrigin == nil { edited = true } else { remember() }
    }

    /// 只记用户自己选的物理屏；主显示器记为空，换了主屏也跟着走。虚拟屏每次都要确认，不记。
    private func noteDisplay() {
        guard let host, host.displays.indices.contains(display.indexOfSelectedItem) else { return }
        chosenDisplay = display.indexOfSelectedItem == host.defaultDisplayIndex ? nil : host.displays[display.indexOfSelectedItem].id
    }

    private func updateQualityButton() { qualityButton?.title = "画质：" + quality.titleOfSelectedItem! }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === address,
           let link = try? Endpoint(address.currentEditor()?.string ?? address.stringValue, code: ""),
           !link.token.isEmpty || link.origin.scheme == "https" {
            code.stringValue = ""
        }
        updateEntry()
    }

    private func updateEntry() {
        let raw = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if signalingOrigin == nil, Endpoint.looksLikeLink(code.stringValue) {
            let pasted = try? Endpoint(raw, code: code.stringValue)
            entry.stringValue = pasted.map { "连接地址 · \(Self.signalingEntry($0.origin))" } ?? "请核对链接和主机地址"
            return
        }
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
        if host != nil { changeHost() }
        code.stringValue = ""
        address.stringValue = raw
        updateEntry()
        fromHome = owner?.showHome != nil
        if Endpoint.looksLikeCode(raw) { begin(); return }
        guard let link = try? Endpoint(raw, code: "") else { window.makeFirstResponder(code); return }
        let known = HostBook.host(link.origin.absoluteString)
        if !link.token.isEmpty || link.origin.scheme == "https" || known?.paired == true { begin(); return }
        target = link.origin
        targetName = Self.name(known, link.origin)
        askCode("口令在对方电脑的 CC 远程主窗口里，是 6 位的“访问口令”。连上后可以记住，以后不用再输。")
    }

    func show(tabOf parent: NSWindow?) {
        window.makeFirstResponder(address)
        if let parent { parent.addTabbedWindow(window, ordered: .above) }
        else { _ = window.cascadeTopLeft(from: NSApp.keyWindow.map { NSPoint(x: $0.frame.minX, y: $0.frame.maxY) } ?? .zero) }
        window.makeKeyAndOrderFront(nil)
    }

    #if LOOPBACK_TEST
    // Exercise the actual secure fields without presenting a window or using the pasteboard.
    var connectionFieldsForTesting: (address: NSSecureTextField, code: NSSecureTextField, preview: NSTextField) {
        (address, code, entry)
    }

    var stageForTesting: StageView { stage }
    var readyForTesting: Bool { receiver?.ready == true && live }
    func requestForTesting() async { _ = try? await api?.request("api/status") }
    var pictureKeptForTesting: Bool { !desktop.isHidden && form.isHidden }
    func useQualityForTesting(_ q: HostSettings.Quality) { useQuality(q) }

    func submitForTesting() async -> String {
        begin()
        guard let pending = task else { preconditionFailure("未提交连接表单") }
        await pending.value
        precondition(address.isEnabled && code.isEnabled && connect.isEnabled && host == nil && api == nil)
        return status.stringValue
    }
    #endif

    func checkLayout() {
        for (w, h) in [(760, 500), (1024, 660), (1600, 1000), (3000, 600)] as [(CGFloat, CGFloat)] {
            let screen = Self.virtualSize(for: CGSize(width: w, height: h))
            precondition(screen.width >= 1280 && screen.height >= 800 && max(screen.width, screen.height) <= 4096 && abs(screen.width / screen.height - w / h) < 0.01, "虚拟屏太小或比例不对")
        }
        precondition(Self.virtualSize(for: CGSize(width: 1600, height: 1000)) == CGSize(width: 1600, height: 1000), "窗口够大时应与窗口一样大")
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
        precondition(!viewer.stage.isHidden && viewer.stage.titleText.contains("查找"), "查找时没有显示进度页")
        viewer.disconnect()
        precondition(viewer.stage.isHidden, "取消后进度页没有收起")
        viewer.checkStages()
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
        viewer.trust.title = "✓ 已记住 · 忘记…"
        root.layoutSubtreeIfNeeded()
        precondition(root.bounds.contains(viewer.trust.convert(viewer.trust.bounds, to: root)) && viewer.trust.target === viewer, "忘记主机的按钮不可见")
        viewer.trust.isHidden = true
        viewer.status.stringValue = savedStatus
        let menu = viewer.desktopActionsMenu()
        let actions = menu.items.filter { !$0.isSeparatorItem }
        precondition(actions.map(\.title) == RemoteAction.allCases.map(\.rawValue) && actions.allSatisfy { $0.target === viewer && $0.image != nil }
            && menu.items.filter(\.isSeparatorItem).count == 2, "桌面操作菜单不完整")
        let more = viewer.moreMenu().items.filter { !$0.isSeparatorItem }
        precondition(more.map(\.action) == [#selector(releaseKeys), #selector(toggleFit(_:)), #selector(refresh), #selector(settings), #selector(addTab)]
            && more.allSatisfy { $0.target === viewer && $0.image != nil }, "更多菜单不完整")
        let buttons = viewer.bar.arrangedSubviews.compactMap { $0 as? NSButton }
        precondition(buttons.first === viewer.net && Array(buttons.dropFirst()).compactMap(\.action) == Self.toolbarGroups.flatMap { $0.map { $0.2 } }
            && buttons.allSatisfy { $0.target === viewer && $0.image != nil }, "浮条按钮或图标缺失")
        precondition(buttons.filter { $0.imagePosition != .imageOnly }.map(\.title).dropFirst() == ["桌面操作", "显示器", "画质：均衡", "断开"], "浮条常用项缺少文字")
        precondition(viewer.muteButton?.action == #selector(toggleMute(_:)), "浮条缺少静音按钮")
        precondition(viewer.micButton?.action == #selector(toggleMic(_:)) && Self.micSupport(["mic"]) == .ready
            && Self.micSupport(["mic-setup"]) == .needsSetup && Self.micSupport(["wheel-phase"]) == .unsupported, "麦克风按钮或能力判断错误")
        #if LOOPBACK_TEST
        viewer.checkMicGate()
        #endif
        let qualities = viewer.qualityMenu().items.filter { !$0.isSeparatorItem }
        precondition(qualities.count == 4 && qualities[1].state == .on && qualities.last?.action == #selector(settings), "画质菜单不完整")
        precondition(Self.health(rtt: 16, loss: 0).0 == "网络良好" && Self.health(rtt: 150, loss: 0).0 == "网络一般"
            && Self.health(rtt: 20, loss: 6).0 == "网络较差" && Self.health(rtt: nil, loss: nil).0 == "正在检测网络", "网络状态判断错误")
        // 刚打开时还没有数据，之后文字变长，两边都不能被切掉。
        viewer.buildStats()
        viewer.signalingOrigin = URL(string: "https://mac.test.ts.net:7443")
        viewer.fillStats()
        let stats = viewer.statsPopover.contentViewController!.view
        stats.setFrameSize(viewer.statsPopover.contentSize)
        stats.layoutSubtreeIfNeeded()
        precondition((viewer.statsValues + [viewer.statsNote]).allSatisfy {
            let box = $0.convert($0.bounds, to: stats)
            return box.minX >= 12 && box.maxX <= stats.bounds.maxX - 12 && box.width >= $0.fittingSize.width - 1 && stats.bounds.contains(box)
        } && viewer.statsValues[1].stringValue == "Tailscale HTTPS", "网络详情的文字被切掉")
        viewer.signalingOrigin = nil
        viewer.statsPopover.contentViewController = nil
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
        viewer.setState("本机控制 · 点击画面恢复")
        viewer.net.title = "网络一般 · 128 ms"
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

    /// 各种整页提示在最小窗口里都要放得下，按钮可点。
    private func checkStages() {
        let root = window.contentView!
        func fits(_ what: String) {
            root.layoutSubtreeIfNeeded()
            func walk(_ v: NSView) {
                guard !v.isHidden else { return }
                if v is NSControl || v is NSProgressIndicator { precondition(root.bounds.contains(v.convert(v.bounds, to: root)), "\(what)超出窗口") }
                v.subviews.forEach(walk)
            }
            precondition(!stage.isHidden && stage.frame == root.bounds, "\(what)没有盖住窗口")
            precondition(form.isHidden, "\(what)下面的表单仍能接到按键")
            walk(stage)
            precondition(stage.buttonOffset < 1.5, "\(what)的按钮没有居中")
        }
        let long = String(repeating: "工作室 Desktop · ", count: 4)
        for step in StageView.Step.allCases {
            stage.progress(step, name: long) {}
            precondition(stage.step == step && stage.buttonTitles == ["取消"])
            fits("连接进度")
        }
        targetName = long
        showFailure(ViewerError("无法连接主机，请检查地址、端口和网络。", transient: true))
        precondition(stage.buttonTitles.first == "重试" && stage.code.isHidden)
        fits("连接失败")
        askCode("口令不对。口令在对方电脑的 CC 远程主窗口里，是 6 位的“访问口令”，不是核对用的数字。")
        precondition(stage.buttonTitles.first == "连接" && !stage.code.isHidden)
        fits("输入口令")
        stage.progress(.verifying, name: long) {} // 多个按钮换成一个
        fits("连接进度")
        stage.lost(attempt: 3, retry: {}, leave: {})
        precondition(stage.buttonTitles == ["立即重试", "断开"] && stage.detailText.contains("3"))
        fits("断线重连")
        // 口令框里按回车只提交一次，也不会触发被盖住的旧按钮。
        let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                     context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        var pressed = 0
        stage.failed(name: "主机", message: "", tips: [], asksCode: true, buttons: [.init(title: "连接", primary: true) { pressed += 1 }])
        root.layoutSubtreeIfNeeded()
        precondition(stage.code.currentEditor() != nil, "口令框没有获得焦点")
        window.sendEvent(enter)
        precondition(pressed == 1, "在口令框里按回车没有提交，或提交了 \(pressed) 次")
        precondition(connect.isHiddenOrHasHiddenAncestor && connect.isEnabled, "回车会落到被盖住的表单")
        typealias S = Host.Session
        precondition(!Host.inUse([], mine: ["a"]) && !Host.inUse([S(id: "a", connectionState: "connected")], mine: ["a"])
            && !Host.inUse([S(id: "b", connectionState: "connecting")], mine: ["a"])
            && Host.inUse([S(id: "a", connectionState: "connected"), S(id: "b", connectionState: "connected")], mine: ["a"]), "占用判断错误")
        precondition(Self.name(KnownHost(origin: "http://192.0.2.1:7444"), URL(string: "http://192.0.2.1:7444")!) == "192.0.2.1", "没有名称时应显示地址")
        stopStream()
        targetName = "主机"
        // 换设置或重连时留住最后的画面，不闪回表单。
        desktop.isHidden = false
        form.isHidden = true
        stopStream(keepPause: true, keepPicture: true)
        precondition(!desktop.isHidden && form.isHidden, "重连时画面被收起")
        stopStream()
        precondition(desktop.isHidden && !form.isHidden)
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
        window.backgroundColor = NSColor(name: nil) {
            $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(srgbRed: 0.118, green: 0.127, blue: 0.127, alpha: 1) : StageView.paper
        }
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
        mark.contentTintColor = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? StageView.jade : StageView.ink }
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
        quality.addItems(withTitles: Self.qualities.map(\.title))
        quality.selectItem(at: 1)
        fps.addItems(withTitles: ["自动帧率", "30 fps", "60 fps", "90 fps", "120 fps"])
        codec.addItems(withTitles: ["自动编码", "H.265", "H.264"])
        form.addArrangedSubview(NSStackView(views: [caption("串流画质"), quality, fps, codec]))
        bitrate.addItems(withTitles: caps.map { $0 == 0 ? "默认码率" : "\($0) Mbps" })
        sound.state = .on
        form.addArrangedSubview(NSStackView(views: [caption("码率上限"), bitrate, sound]))
        for control in [display, quality, fps, codec, bitrate, sound] as [NSControl] {
            control.target = self
            control.action = #selector(optionChanged(_:))
        }
        for (pref, box) in inputBoxes {
            box.state = pref.value ? .on : .off
            box.toolTip = pref.help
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
        trust.toolTip = "记住后，这台 Mac 以后连接该主机不用口令。要在主机上核对数字并允许。"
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
        net.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        bar.addArrangedSubview(net)
        state.font = .systemFont(ofSize: 12)
        state.textColor = .secondaryLabelColor
        // 窄窗口时只截断状态文字，按钮始终完整。
        state.lineBreakMode = .byTruncatingTail
        // 液态玻璃的内层视图用 250 往 10×10 缩，边距和状态文字要比它强一点，否则浮条被压扁。
        state.setContentCompressionResistancePriority(.init(251), for: .horizontal)
        for side in [NSLayoutConstraint.Orientation.horizontal, .vertical] { bar.setHuggingPriority(.init(251), for: side) }
        bar.addArrangedSubview(state)
        bar.setCustomSpacing(8, after: state)
        for group in Self.toolbarGroups {
            let gap = NSBox()
            gap.boxType = .separator
            gap.heightAnchor.constraint(equalToConstant: 16).isActive = true
            bar.addArrangedSubview(gap)
            for (symbol, help, action) in group {
                let button = Self.toolbarButton(symbol, help: help, target: self, action: action)
                if action == #selector(leave) { button.contentTintColor = .systemRed }
                if action == #selector(switchQuality(_:)) { qualityButton = button }
                if action == #selector(toggleMute(_:)) { muteButton = button }
                if action == #selector(toggleMic(_:)) { micButton = button }
                bar.addArrangedSubview(button)
            }
        }
        updateQualityButton()
        renderStats()
        stage.covered = form
        root.addSubview(stage)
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
            stage.leadingAnchor.constraint(equalTo: root.leadingAnchor), stage.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stage.topAnchor.constraint(equalTo: root.topAnchor), stage.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            form.centerXAnchor.constraint(equalTo: root.centerXAnchor), form.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            chromeGuide.leadingAnchor.constraint(equalTo: desktop.leadingAnchor), chromeGuide.topAnchor.constraint(equalTo: desktop.topAnchor),
            chrome.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 8),
            chrome.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -8),
            chrome.topAnchor.constraint(greaterThanOrEqualTo: safe.topAnchor, constant: 8),
            chrome.bottomAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor, constant: -8),
            chrome.widthAnchor.constraint(lessThanOrEqualTo: desktop.widthAnchor, constant: -24), hug])
        desktop.captureChanged = { [weak self] text in
            self?.setState(text)
            if text.hasPrefix("本机") { self?.chrome.isHidden = false }
        }
    }

    private var inputBoxes: [(InputPref, NSButton)] {
        [(.systemKeys, systemKeys), (.gestures, gestures), (.autoCapture, autoCapture), (.clipboard, clipboardBox)]
    }

    /// 浮条上只留需要用户知道或动手的提示，“远程控制”“本机控制”这类平常状态不占位置。
    private func setState(_ text: String) {
        state.stringValue = text
        state.toolTip = text
        state.isHidden = !text.contains("点击") && (text.hasPrefix("远程控制") || text.hasPrefix("本机控制"))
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
        stopStream(keepPause: true, keepPicture: true)
        setState("正在切换…")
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
        let inputOriginals = [systemKeys, gestures, autoCapture, clipboardBox]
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
                self.noteDisplay()
                self.remember()
                DispatchQueue.main.async { [weak self, weak peer] in
                    guard let self, let peer, self.receiver === peer else { return }
                    self.refresh()
                }
            }
        }
    }

    // 仅保存本次改动，避免旧窗口覆盖其他窗口刚更新的偏好。
    @objc private func inputChanged(_ box: NSButton) {
        inputBoxes.first { $0.1 === box }?.0.value = box.state == .on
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
        menu.appearance = chrome.appearance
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

    func qualityMenu() -> NSMenu {
        let menu = NSMenu(title: "画质")
        for q in HostSettings.Quality.allCases {
            let item = NSMenuItem(title: "\(q.title)（\(q.hint)）", action: #selector(pickQuality(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = q.rawValue
            item.state = q == currentSettings.quality ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(Self.menuItem("更多连接设置…", symbol: "slider.horizontal.3", action: #selector(settings), target: self))
        return menu
    }

    @objc private func switchQuality(_ sender: NSButton) {
        guard receiver?.ready == true else { return }
        popUp(qualityMenu(), below: sender)
    }

    @objc private func pickQuality(_ item: NSMenuItem) {
        guard let q = (item.representedObject as? String).flatMap(HostSettings.Quality.init) else { return }
        useQuality(q)
    }

    private func useQuality(_ q: HostSettings.Quality) {
        guard receiver?.ready == true, q != currentSettings.quality else { return }
        quality.selectItem(at: Self.qualities.firstIndex(of: q)!)
        remember()
        refresh()
    }

    // 低频操作。配对入口只在主机支持时出现。
    func moreMenu() -> NSMenu {
        let menu = NSMenu(title: "更多")
        menu.addItem(Self.menuItem("释放键鼠（⌃⌥Esc）", symbol: "cursorarrow.rays", action: #selector(releaseKeys), target: self))
        menu.addItem(Self.menuItem(desktop.fill ? "保持比例" : "裁剪铺满", symbol: desktop.fill ? "aspectratio" : "crop", action: #selector(toggleFit(_:)), target: self))
        menu.addItem(Self.menuItem("刷新画面", symbol: "arrow.clockwise", action: #selector(refresh), target: self))
        menu.addItem(.separator())
        if canTrust {
            menu.addItem(Self.menuItem(api?.isTrusted == true ? "已记住 · 忘记…" : "记住这台电脑…", symbol: api?.isTrusted == true ? "checkmark.seal" : "lock", action: #selector(toggleTrust), target: self))
        }
        menu.addItem(Self.menuItem("连接设置…", symbol: "slider.horizontal.3", action: #selector(settings), target: self))
        menu.addItem(Self.menuItem("新建标签页", symbol: "plus.rectangle.on.rectangle", action: #selector(addTab), target: self))
        return menu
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
            self.noteDisplay()
            self.remember()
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
        case .inputSource: return "globe"
        }
    }

    // 桌面、窗口总览和远程输入法。
    private func desktopActionsMenu() -> NSMenu {
        let menu = NSMenu(title: "桌面操作")
        for action in RemoteAction.allCases {
            if action == .inputSource, host != nil,
               !desktop.input.macOSHost || desktop.input.inputFeatures.contains("caps-lock") { continue }
            if action == .missionControl || action == .inputSource { menu.addItem(.separator()) }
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

    /// 浮条最前面的网络状态。
    static func health(rtt: Int?, loss: Double?) -> (String, NSColor) {
        guard let rtt else { return ("正在检测网络", .secondaryLabelColor) }
        if rtt > 200 || (loss ?? 0) > 3 { return ("网络较差", .systemRed) }
        if rtt > 100 || (loss ?? 0) > 1 { return ("网络一般", .systemOrange) }
        return ("网络良好", .systemGreen)
    }
    private lazy var smoother = NSButton(title: "改用流畅画质", target: self, action: #selector(goSmooth))
    @objc private func goSmooth() {
        statsPopover.performClose(nil)
        useQuality(.smooth)
    }

    private func renderStats() {
        let (text, color) = Self.health(rtt: link?.rttMs, loss: link?.lossPercent)
        let next = text + (link?.rttMs.map { " · \($0) ms" } ?? "")
        if net.title != next {
            // 只有圆点带颜色，文字保持白色，任何画面上都看得清。
            net.attributedTitle = NSAttributedString(string: next, attributes: [.foregroundColor: NSColor.labelColor, .font: net.font!])
            net.setAccessibilityLabel(next)
        }
        net.contentTintColor = color
        smoother.isHidden = color == .systemGreen || link == nil || currentSettings.quality == .smooth
        if statsPopover.isShown { fillStats() }
    }

    private func fillStats() {
        for (label, row) in zip(statsValues, statsRows()) { label.stringValue = row.1 }
        statsNote.stringValue = link?.path == "Tailscale 隧道" && hostStats?.tailscale == nil
            ? "媒体经过 Tailscale，无法判断底层是直连还是 DERP 中继。"
            : "每秒刷新，重连后重新采样。不显示真实 IP 和设备域名。"
        // 弹窗不会跟着内容变大，不改的话文字会被两边切掉。
        if let view = statsPopover.contentViewController?.view { statsPopover.contentSize = view.fittingSize }
    }

    @objc private func showStats(_ sender: NSButton) {
        guard receiver?.ready == true else { return }
        if statsPopover.isShown { statsPopover.performClose(nil); return }
        buildStats()
        statsPopover.delegate = self
        statsPopover.appearance = chrome.appearance
        statsPopover.behavior = .transient
        let above = chrome.frame.midY < desktop.bounds.midY
        statsPopover.show(relativeTo: sender.bounds, of: sender, preferredEdge: above != sender.isFlipped ? .maxY : .minY)
        renderStats()
        sampleHostStats()
    }

    private func buildStats() {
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
        let stack = NSStackView(views: [grid, smoother, statsNote])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        let controller = NSViewController()
        controller.view = stack
        statsPopover.contentViewController = controller
        fillStats()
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

    // MARK: 把麦克风传给对方

    #if LOOPBACK_TEST
    /// 只在画面里采集：没打开、对方不支持、移出画面都不能碰麦克风。
    private func checkMicGate() {
        let saved = (mic, InputPref.microphone.value, desktop.input.inputFeatures)
        defer { (mic, InputPref.microphone.value, desktop.input.inputFeatures) = saved }
        mic = Microphone(capture: MicCapture(voice: { _ in {} }, plain: { _ in {} }, devices: { .init(input: 1, output: 2) }))
        mic.permission = { .authorized }
        func wait(_ seconds: Double) { RunLoop.main.run(until: Date() + seconds) }
        InputPref.microphone.value = false
        desktop.input.inputFeatures = [MicPacket.feature]
        updateMic(controlling: true)
        precondition(!mic.active, "没打开就采集了")
        InputPref.microphone.value = true
        desktop.input.inputFeatures = ["mic-setup"]
        updateMic(controlling: true)
        precondition(!mic.active, "对方没装驱动也采集了")
        desktop.input.inputFeatures = [MicPacket.feature]
        updateMic(controlling: true)
        precondition(mic.active && micButton?.contentTintColor == .systemOrange, "移进画面没有采集")
        updateMic(controlling: false)
        wait(0.2)
        updateMic(controlling: true)
        wait(0.6)
        precondition(mic.active, "路过画面边缘就断了")
        updateMic(controlling: false)
        let limit = Date() + 10 // 机器忙时定时器会晚一点
        while mic.active, Date() < limit { wait(0.05) }
        precondition(!mic.active && !micOn, "移出画面后还在采集")
        updateMic(controlling: true)
        stopMic()
        precondition(!mic.active, "断开后还在采集")
        print("麦克风只在画面里采集，移出半秒后停，没打开或对方不支持时不采集")
    }
    #endif

    enum MicSupport { case ready, needsSetup, unsupported }
    static func micSupport(_ features: Set<String>) -> MicSupport {
        features.contains(MicPacket.feature) ? .ready : features.contains("mic-setup") ? .needsSetup : .unsupported
    }

    /// 只在接管画面时采集。移出画面等半秒再停，路过边缘时不断开。
    private func updateMic(controlling: Bool) {
        micStop?.invalidate()
        micStop = nil
        let wanted = InputPref.microphone.value && Self.micSupport(desktop.input.inputFeatures) == .ready
        if wanted && controlling {
            if !micOn {
                mic.onFrame = { [weak self] in self?.receiver?.sendMic($0) }
                mic.onError = { [weak self] text in
                    guard let self else { return }
                    if !self.mic.active { self.stopMic() } // 没有权限；其他情况它自己会重试
                    self.desktop.flash(text)
                }
                micOn = true
                mic.start()
            }
        } else if wanted && micOn {
            let stop = Timer(timeInterval: 0.5, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.stopMic() } }
            micStop = stop
            RunLoop.main.add(stop, forMode: .common)
        } else { stopMic() }
        updateMicButton()
    }

    private func stopMic() {
        micStop?.invalidate()
        micStop = nil
        guard micOn else { return }
        micOn = false
        mic.stop()
        updateMicButton()
    }

    private func updateMicButton() {
        guard let button = micButton else { return }
        let on = InputPref.microphone.value && Self.micSupport(desktop.input.inputFeatures) == .ready
        let help = !on ? "把麦克风传给对方" : micOn ? "正在传麦克风，点一下关闭" : "鼠标移进画面就传麦克风，点一下关闭"
        button.image = NSImage(systemSymbolName: on ? "mic.fill" : "mic.slash.fill", accessibilityDescription: help)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        button.contentTintColor = micOn ? .systemOrange : .labelColor
        button.toolTip = help
        button.setAccessibilityLabel(help)
        button.isHidden = receiver != nil && !desktop.input.macOSHost
    }

    private func explainMic(_ title: String, _ info: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        alert.beginSheetModal(for: window)
    }

    @objc private func toggleMic(_ sender: Any?) {
        guard receiver?.ready == true, window.attachedSheet == nil else { return }
        let support = Self.micSupport(desktop.input.inputFeatures)
        if support == .ready, InputPref.microphone.value {
            InputPref.microphone.value = false
            stopMic()
            return updateMicButton()
        }
        switch support {
        case .unsupported:
            explainMic("对方还不能接收麦克风", "请先把对方电脑上的 CC 远程更新到最新版，再重新连接。目前只支持 Mac。")
        case .needsSetup:
            explainMic("对方还没装“CC 远程麦克风”", "在对方电脑屏幕顶部的菜单栏点 CC 远程图标，选“安装 CC 远程麦克风…”，按提示输入那台电脑的管理员密码。装好后重新连接。")
        case .ready:
            // 在这里问权限，免得移进画面时才弹窗打断操作。
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] allowed in
                DispatchQueue.main.async { self?.enableMic(allowed) }
            }
        }
    }

    private func enableMic(_ allowed: Bool) {
        guard receiver?.ready == true, window.attachedSheet == nil else { return }
        guard allowed else {
            return explainMic("没有麦克风权限", "请在系统设置 → 隐私与安全性 → 麦克风中允许 CC 远程，再试一次。")
        }
        InputPref.microphone.value = true
        updateMicButton()
        let alert = NSAlert()
        alert.messageText = "鼠标在画面里时，会把你的麦克风传给对方"
        alert.informativeText = "在对方电脑的语音输入法或会议软件里，把麦克风选成“CC 远程麦克风”。用蓝牙耳机的麦克风时，听到的声音会变差，这是系统的限制。"
        alert.addButton(withTitle: "好")
        let needsKeys = systemKeys.state != .on || !AXIsProcessTrusted()
        if needsKeys {
            alert.informativeText += "\n\n建议同时打开“接管系统快捷键”，否则按语音键时，两台电脑的语音工具可能一起启动，把字打两遍。"
            alert.buttons[0].title = "一起打开"
            alert.addButton(withTitle: "先不用")
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, needsKeys, response == .alertFirstButtonReturn else { return }
            self.systemKeys.state = .on
            self.inputChanged(self.systemKeys)
            self.applyInputPreferences()
        }
    }

    @objc private func toggleFit(_ sender: Any?) { desktop.fill.toggle() }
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

    private func stopStream(keepPause: Bool = false, keepPicture: Bool = false) {
        live = false
        lanTask?.cancel()
        lanTask = nil
        moving = false
        tip?.removeFromSuperview()
        tip = nil
        grip.finishDrag()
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
        desktop.stop(keepPause: keepPause, keepPicture: keepPicture)
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .abort) }
        stopMic()
        receiver?.close()
        receiver = nil
        if let api, let sessionID { retirement = Task { await api.retire(sessionID) } }
        sessionID = nil
        smartSize = nil
        guard !keepPicture else { return }
        desktop.isHidden = true
        form.isHidden = false
        stage.isHidden = true
    }

    /// 从浮条或整页提示里断开：有主面板就回主面板，否则停在表单。
    @objc private func leave() {
        disconnect()
        guard let owner, owner.showHome != nil else { return }
        window.close()
        owner.goHome()
    }
    private func cancelConnecting() { if fromHome { leave() } else { disconnect() } }

    @objc func disconnect() {
        task?.cancel()
        task = nil
        stopStream()
        fitConfirmed = false
        fitStarted = false
        (lostAt, attempt) = (nil, 0)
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
        trust.isHidden = !canTrust
        trust.title = api?.isTrusted == true ? "✓ 已记住 · 忘记…" : "记住这台电脑…"
    }
    // 用口令登录就会自动记住的主机，不再给另外配对的入口。
    private var canTrust: Bool { host?.pairingSupported == true && (api?.isTrusted == true || api?.remembers != true) }

    @objc private func toggleTrust() {
        guard let api, window.attachedSheet == nil else { return }
        if api.isTrusted {
            let alert = NSAlert()
            alert.messageText = "忘记这台主机？"
            alert.informativeText = "本机将删除配对密钥，下次连接需要口令。主机上的记录要在主机的「已记住的设备」里移除。"
            alert.addButton(withTitle: "取消").keyEquivalent = "\r"
            alert.addButton(withTitle: "忘记").hasDestructiveAction = true
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertSecondButtonReturn else { return }
                api.forgetPairing()
                self?.updateTrust()
                self?.notePaired()
            }
            return
        }
        desktop.releaseControl()
        trust.isEnabled = false
        pairingTask = Task { [weak self] in
            defer { self?.trust.isEnabled = true; self?.pairingTask = nil }
            do {
                let name = Foundation.Host.current().localizedName ?? "Mac"
                let request = try await api.requestPairing(deviceName: name)
                guard let self, let code = request["code"] as? String, !Task.isCancelled else { return }
                let alert = NSAlert()
                alert.messageText = "请到主机上点「允许」"
                alert.informativeText = "主机会弹出确认窗口，核对两边的数字一致就点「允许」。这个数字不用输入，5 分钟内有效。"
                let label = NSTextField(labelWithString: code)
                label.font = .monospacedSystemFont(ofSize: 30, weight: .semibold)
                label.alignment = .center
                label.setAccessibilityLabel("核对数字 " + code.map(String.init).joined(separator: " "))
                label.frame = NSRect(x: 0, y: 0, width: 260, height: 40)
                alert.accessoryView = label
                alert.addButton(withTitle: "取消")
                alert.beginSheetModal(for: self.window) { [weak self] _ in self?.pairingTask?.cancel() }
                // 主机确认后设备出现在可信列表；轮询到过期为止，取消或关窗即停止。
                for _ in 0..<300 where !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    if try await api.pairingStatus()["trusted"] as? Bool == true {
                        if let sheet = self.window.attachedSheet { self.window.endSheet(sheet) }
                        self.updateTrust()
                        self.notePaired()
                        self.notice("已记住这台主机，以后连接不用口令，可随时在此忘记。")
                        return
                    }
                }
                if !Task.isCancelled, let sheet = self.window.attachedSheet {
                    self.window.endSheet(sheet)
                    self.notice("主机一直没有允许，请重新发起。")
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                if let sheet = self.window.attachedSheet { self.window.endSheet(sheet) }
                self.notice((error as? ViewerError)?.message ?? "配对失败，请稍后重试。")
            }
        }
    }

    private func notePaired() {
        guard let book else { return }
        if api?.isTrusted == true { note { $0.name = self.targetName } } else { HostBook.update(book) { $0.paired = false } }
        if !moving { watchLAN() }
    }

    /// 连着的时候记下这台主机。指纹只在核实过时才给：已配对的由主机签名核实，Tailscale 由证书核实。
    private func note(_ change: (inout KnownHost) -> Void) {
        guard let api, let host else { return }
        let origin = api.origin.absoluteString
        HostBook.record(origin, fingerprint: trusted ? api.identity : nil, claimed: host.pairingHostFingerprint, lan: host.lanOrigins) {
            $0.paired = api.isTrusted
            change(&$0)
        }
        book = origin
    }

    /// 配对结果。正在看远程画面时表单不可见，另外弹出说明。
    private func notice(_ text: String) {
        status.stringValue = text
        guard live else { return }
        DispatchQueue.main.async { [weak self] in // 等上一个弹窗收起
            guard let self, self.live, self.window.attachedSheet == nil else { return }
            let alert = NSAlert()
            alert.messageText = text
            alert.beginSheetModal(for: self.window)
        }
    }

    /// 每台主机只提示一次；之后在「更多」里配对。Tailscale 本来就不用口令，不提示。
    private func offerPairing() {
        guard tip == nil, canTrust, api?.isTrusted == false, signalingOrigin?.scheme == "http", let book,
              HostBook.host(book)?.askedPairing != true else { return }
        let done = { [weak self] in
            HostBook.update(book) { $0.askedPairing = true }
            self?.tip?.removeFromSuperview()
            self?.tip = nil
        }
        let card = PairTip(pair: { [weak self] in done(); self?.toggleTrust() }, later: done)
        desktop.addSubview(card)
        NSLayoutConstraint.activate([card.trailingAnchor.constraint(equalTo: desktop.trailingAnchor, constant: -14),
                                     card.bottomAnchor.constraint(equalTo: desktop.bottomAnchor, constant: -14)])
        tip = card
        desktop.tip = card
    }

    // MARK: 进度、失败和重连

    /// 换设置和重连时画面还在，不盖进度页。
    private func advance(_ step: StageView.Step) {
        guard desktop.isHidden else { return }
        stage.progress(step, name: targetName) { [weak self] in self?.cancelConnecting() }
    }

    private var homeButton: StageView.Button {
        owner?.showHome != nil ? .init(title: "回到首页") { [weak self] in self?.leave() }
            : .init(title: "更换主机") { [weak self] in self?.changeHost() }
    }

    private func askCode(_ message: String) {
        stage.failed(name: targetName, message: message, tips: [], asksCode: true, buttons: [
            .init(title: "连接", primary: true) { [weak self] in
                guard let self, !self.stage.code.stringValue.isEmpty else { return }
                self.code.stringValue = self.stage.code.stringValue
                self.begin()
            }, homeButton])
    }

    private func showFailure(_ error: ViewerError) {
        let tailnet = Tailnet.matches(target?.host ?? "")
        if !tailnet, Self.needsCode(error) { askCode(error.message); return }
        let tips = !error.transient ? [] : ["对方电脑是否开机、没有睡眠，CC 远程是否在运行",
                                            tailnet ? "两台电脑的 Tailscale 是否都已连接" : "两台电脑是否在同一网络，对方的地址是否变了"]
        stage.failed(name: targetName, message: error.message, tips: tips, asksCode: false, buttons: [
            .init(title: "重试", primary: true) { [weak self] in self?.begin() },
            .init(title: "调整连接设置") { [weak self] in
                self?.stage.isHidden = true
                self?.form.isHidden = false
            }, homeButton])
    }

    private static func needsCode(_ error: ViewerError) -> Bool { ["session_required", "passcode_rejected", "pairing_revoked"].contains(error.code) }

    private func giveUp(_ error: ViewerError) {
        disconnect()
        if Self.needsCode(error) { reset() } // 回到还没登录的状态，接着能重新输口令
        status.stringValue = error.message
        showFailure(error)
    }

    // MARK: 选线路

    private func usable(_ origin: String) -> Bool { blocked[origin].map { Date().timeIntervalSince($0) > 300 } ?? true }

    /// 登录主机。记住过、又有几个地址的，自动用能连上的里面最好的：只带配对签名，offer 时再核对主机签名。
    /// 用户给了口令就只连给定的地址，口令不会发到别处。
    private func login(_ given: URL, token: String) async throws -> (HostAPI, Host) {
        if token.isEmpty, let known = HostBook.host(given.absoluteString), let print = known.fingerprint,
           known.origins.count > 1, HostAPI.remembers(print) {
            var last: ViewerError?
            // 重连时可能是整个网络断过，停用的地址也再试，排在后面。
            let resting = lostAt == nil ? [] : known.origins.filter { !usable($0) }
            for var left in [known.origins.filter(usable), resting] {
                while let next = await Routes.race(left).first?.origin, let url = URL(string: next) {
                    try Task.checkCancellation()
                    left.removeAll { $0 == next }
                    let service = HostAPI(url, expecting: print)
                    do { return (service, try await service.load("")) } catch {
                        try Task.checkCancellation()
                        let why = error as? ViewerError
                        if why?.transient != true { blocked[next] = Date() }
                        if url == given { last = why }
                    }
                }
            }
            try Task.checkCancellation()
            if let last, last.transient { throw last }
        }
        let service = HostAPI(given)
        return (service, try await service.load(token))
    }

    /// 自动选的地址登录后没连成，不再用它。还有别的地址可试时返回 true。
    private func dropRoute() -> Bool {
        guard let api, api.expected != nil else { return false }
        // 网页接口通、画面不通的局域网，换过去一次就够了，等用户自己重连再试，免得隔几分钟卡一次。
        blocked[api.origin.absoluteString] = movedTo == api.origin ? .distantFuture : Date()
        movedTo = nil
        return book.flatMap(HostBook.host)?.origins.contains(where: usable) == true
    }

    /// 第一次连接没成。线路的问题就换下一个地址，否则停下来告诉用户。
    private func lose(_ why: ViewerError, route: Bool = false) {
        guard route || why.transient || why.code == "identity", !smart, let target, dropRoute() else { giveUp(why); return }
        task?.cancel()
        stopStream()
        (api, host) = (nil, nil)
        advance(.finding)
        task = Task {
            do { try await enter(target, token: "") } catch {
                guard !Task.isCancelled else { return }
                lose(error as? ViewerError ?? ViewerError("连接失败，请检查主机、网络和编码设置。"))
            }
        }
    }

    /// 走 Tailscale 等线路时，留意局域网能不能连，能连就换过去。只对记住的主机这样做。
    private func watchLAN() {
        lanTask?.cancel()
        lanTask = nil
        guard live, let api, api.isTrusted, let print = api.identity, Routes.rank(api.origin.absoluteString) > 0 else { return }
        lanTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.lanInterval * 1e9))
                guard let left = self?.lanRoutes(), !left.isEmpty, let next = await Routes.race(left).first?.origin else { continue }
                // 刚接上网线、Wi‑Fi 时会时通时断，隔一秒再确认一次。
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, await !Routes.race([next]).isEmpty, let url = URL(string: next) else { continue }
                if await self?.move(to: url, print) == true { return }
            }
        }
    }
    #if LOOPBACK_TEST
    static var lanInterval = 10.0
    var routeForTesting: String? { receiver == nil ? nil : api?.origin.absoluteString }
    #else
    private static let lanInterval = 10.0
    #endif

    private func lanRoutes() -> [String] {
        guard canMove, let book else { return [] }
        return (HostBook.host(book)?.origins ?? []).filter { Routes.rank($0) == 0 && usable($0) }
    }
    /// 正在操作、开着对话框或用着虚拟屏时不换。
    private var canMove: Bool {
        live && !smart && !following && receiver?.ready == true && desktop.input.idle && window.attachedSheet == nil && pairingTask == nil
    }

    /// 先在局域网地址上协商并核对主机签名，都对了才放掉旧线路；冒充的设备打断不了现在的画面。
    private func move(to url: URL, _ print: String) async -> Bool {
        let service = HostAPI(url, expecting: print)
        let peer = Receiver()
        do {
            let remote = try await service.load("")
            guard !Task.isCancelled, canMove, !Host.inUse(remote.sessions ?? [], mine: mySessions), let host,
                  let screen = host.displays[safe: display.indexOfSelectedItem], let index = remote.displays.firstIndex(where: { $0.id == screen.id }) else { peer.close(); return false }
            (moving, lostWhileMoving) = (true, false)
            let offer = try await negotiate(peer, host: remote, api: service, target: remote.displays[index])
            guard !Task.isCancelled else {
                peer.close()
                Task { await service.retire(offer.sessionID) }
                return true
            }
            let me = lanTask
            lanTask = nil // stopStream 会取消它，而这里正跑在它里面
            stopStream(keepPause: true, keepPicture: true)
            lanTask = me
            lostAt = Date() // 新线路没出画面就按断线处理，回到原来的线路
            adopt(remote, service)
            display.selectItem(at: index)
            signalingOrigin = url
            movedTo = url
            updateEntry()
            install(peer, host: remote, api: service)
            do { try await accept(offer, peer) } catch { if receiver === peer { failed(error.localizedDescription) } }
            return true
        } catch {
            peer.close()
            guard !Task.isCancelled else { return true }
            if (error as? ViewerError)?.transient != true { blocked[url.absoluteString] = Date() }
            let lost = lostWhileMoving
            (moving, lostWhileMoving) = (false, false)
            if lost { reconnect() }
            return lost
        }
    }

    // 没配对的普通连接不自动重连：换了网络后，同一个地址可能是别人的设备。
    private var trusted: Bool { api?.isTrusted == true || Tailnet.matches(signalingOrigin?.host ?? "") }

    private func reconnect(now: Bool = false) {
        let since = lostAt ?? Date()
        guard Date().timeIntervalSince(since) < 300 else {
            giveUp(ViewerError("连接已断开，5 分钟内没有恢复。", transient: true))
            return
        }
        lostAt = since
        if now { blocked = [:] }
        task?.cancel()
        stopStream(keepPause: true, keepPicture: true)
        retirement = nil // 主机可能已经不在，不等它回应
        chrome.isHidden = true
        if !now || attempt == 0 { attempt += 1 }
        stage.lost(attempt: attempt, retry: { [weak self] in self?.reconnect(now: true) }, leave: { [weak self] in self?.leave() })
        let wait = now ? 0 : min(15, 1 << min(attempt - 1, 4))
        task = Task {
            var entered = false
            do {
                try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
                guard let origin = book.flatMap(URL.init(string:)) else { return }
                let (service, remote) = try await login(origin, token: "")
                try Task.checkCancellation()
                // 重连期间在主面板忘记了配对：没有签名可核对，不能只凭地址连上去。
                guard service.isTrusted || Tailnet.matches(service.origin.host ?? "") else {
                    throw ViewerError("本机已忘记这台主机的配对。请输入访问口令重新连接。", code: "session_required")
                }
                if Host.inUse(remote.sessions ?? [], mine: mySessions) {
                    throw ViewerError("另一台设备正在控制这台主机，已停止自动重连。点“重试”会接管，并断开那台设备。", code: "in-use")
                }
                let watching = smart ? nil : host?.displays[safe: display.indexOfSelectedItem]?.id
                let wasSmart = smart
                adopt(remote, service)
                signalingOrigin = service.origin
                updateEntry()
                entered = true
                if wasSmart, remote.platform == "macos" { display.selectItem(at: remote.displays.count) }
                else if let i = remote.displays.firstIndex(where: { $0.id == watching }) { display.selectItem(at: i) }
                try await stream(host: remote, api: service)
            } catch {
                guard !Task.isCancelled else { return }
                let why = error as? ViewerError ?? ViewerError("连接失败，请检查主机、网络和编码设置。")
                let next = entered && (why.transient || why.code == "identity") && dropRoute()
                if why.transient || next { reconnect() } else { giveUp(why) }
            }
        }
    }

    /// 记下主机信息并列出显示器，选中上次用的那块，没有就用主显示器。
    private func adopt(_ remote: Host, _ service: HostAPI) {
        host = remote
        api = service
        display.removeAllItems()
        for (i, screen) in remote.displays.enumerated() {
            display.addItem(withTitle: "\(i + 1) · \(screen.name)   \(screen.pixelWidth)×\(screen.pixelHeight)\(screen.degradedNote ?? "")")
        }
        if remote.platform == "macos" {
            display.addItem(withTitle: remote.fit == .temporary ? "临时虚拟屏 · 随窗口适配…" : "虚拟屏 · 随窗口适配…")
        }
        if let index = remote.displays.firstIndex(where: { $0.id == chosenDisplay }) ?? remote.defaultDisplayIndex { display.selectItem(at: index) }
    }

    private func reset() {
        edited = false
        stage.isHidden = true
        form.isHidden = false
        api = nil
        host = nil
        signalingOrigin = nil
        book = nil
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
        let rawAddress = address.currentEditor()?.string ?? address.stringValue
        let rawCode = code.currentEditor()?.string ?? code.stringValue
        let nearbyCode = host == nil ? Endpoint.nearbyCode(address: rawAddress, code: rawCode) : nil
        if nearbyCode != nil {
            address.isEnabled = false
            code.isEnabled = false
        }
        blocked = [:]
        connect.isEnabled = false
        display.isEnabled = false
        cancel.isHidden = false
        cancel.action = #selector(disconnect)
        cancel.title = "取消"
        status.stringValue = nearbyCode != nil ? "正在查找局域网内的 Mac…" : "正在连接…"
        for (pref, box) in inputBoxes { box.state = pref.value ? .on : .off } // 可能在主面板或别的窗口改过
        if nearbyCode != nil { stage.searching { [weak self] in self?.cancelConnecting() } }
        else if host != nil { advance(.verifying) }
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
                        link = try Endpoint(rawAddress, code: rawCode)
                    }
                    address.isEnabled = false
                    code.isEnabled = false
                    address.stringValue = link.origin.absoluteString
                    code.stringValue = ""
                    signalingOrigin = link.origin
                    target = link.origin
                    book = link.origin.absoluteString
                    updateEntry()
                    let known = HostBook.host(link.origin.absoluteString)
                    targetName = Self.name(known, link.origin)
                    if edited { remember() } else { apply(known?.settings ?? HostSettings()) }
                    advance(.finding)
                    try await enter(link.origin, token: link.token)
                }
            } catch {
                guard !Task.isCancelled else { return }
                let why = error as? ViewerError ?? ViewerError("连接失败，请检查主机、网络和编码设置。")
                // 地址填错、没选附近设备这类还没开始连的，留在表单里改。
                if signalingOrigin != nil { lose(why) } else { disconnect(); status.stringValue = why.message }
            }
        }
    }

    private func enter(_ given: URL, token: String) async throws {
        let (service, remote) = try await login(given, token: token)
        try Task.checkCancellation()
        window.title = remote.name?.isEmpty == false ? remote.name! : (given.host ?? "CC 远程")
        targetName = window.title
        guard remote.defaultDisplayIndex != nil else { throw ViewerError("主机没有可用显示器。") }
        unremembered = await service.remember(passcode: token, deviceName: Foundation.Host.current().localizedName ?? "Mac")
        try Task.checkCancellation()
        adopt(remote, service)
        signalingOrigin = service.origin
        updateEntry()
        status.stringValue = remote.accessibility == false ? "主机未授权辅助功能，可能只能观看。" : "选择物理屏仅在本机缩放，不改变主机排列。"
        updateTrust()
        // 首次读取后直接用主显示器和默认参数连接，不再停在参数表单；显示器等可在浮条里切换。失败时表单保留供调整。
        try await stream(host: remote, api: service)
    }

    private var unremembered: String? // 主机没记住本机的原因，出画面后告诉用户
    private var following = false
    private func automaticRate(_ target: Display) -> Int {
        let cap = min(Double(window.screen?.maximumFramesPerSecond ?? 60), (target.refreshRate ?? 60).rounded())
        return [120, 90, 60, 30].first { Double($0) <= cap } ?? 60
    }

    // 主机报告刚点开的应用只在另一块屏上。原地换画面，不重连；虚拟屏适配中不离开，以免主机回收临时屏。
    private func followWindow(to id: String) {
        // 上一次切换未完成时不叠加，否则菜单会与实际画面不一致。
        guard !following, let peer = receiver, peer.ready, window.attachedSheet == nil, !smart, let api, let host, let sessionID,
              let index = host.displays.firstIndex(where: { $0.id == id }), index != display.indexOfSelectedItem else { return }
        let picked = display.indexOfSelectedItem
        let selectedRate = [0, 30, 60, 90, 120][fps.indexOfSelectedItem]
        let rate = selectedRate == 0 ? automaticRate(host.displays[index]) : selectedRate
        following = true
        Task { [weak self] in
            defer { self?.following = false }
            let switched = (try? await api.request("api/sessions/\(sessionID)/display", ["displayId": id, "fps": rate])) != nil
            // 等待期间用户自己换了屏或重连，以用户的选择为准。
            guard let self, self.receiver === peer, peer.ready, self.display.indexOfSelectedItem == picked else { return }
            self.display.selectItem(at: index)
            if !switched { self.refresh() }
        }
    }

    private func stream(host: Host, api: HostAPI) async throws {
        if let id = host.pairingHostFingerprint, owner?.isControlledBy(id) == true {
            throw ViewerError(Self.reverseControl(host.name))
        }
        let target: Display
        let selectedRate = [0, 30, 60, 90, 120][fps.indexOfSelectedItem]
        if smart {
            guard fitConfirmed else { throw ViewerError("请确认是否使用虚拟显示器。") }
            let size = desktop.bounds.size
            let screen = Self.virtualSize(for: size)
            var body: [String: Any] = ["width": Int(screen.width), "height": Int(screen.height), "hiDPI": true, "refreshRate": max(60, selectedRate)]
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
        advance(.verifying)
        let peer = Receiver()
        install(peer, host: host, api: api)
        let offer = try await negotiate(peer, host: host, api: api, target: target)
        guard !Task.isCancelled else { Task { await api.retire(offer.sessionID) }; return }
        advance(.waiting)
        try await accept(offer, peer)
    }

    /// 虚拟屏跟窗口同比例，但不小于 1280×800：再小很多应用缩不进去，会伸到屏幕外。窗口更小时整体缩小显示。
    static func virtualSize(for window: CGSize) -> CGSize {
        let factor = min(4096 / max(window.width, window.height), max(1, 1280 / window.width, 800 / window.height))
        return CGSize(width: (window.width * factor).rounded(), height: (window.height * factor).rounded())
    }

    private struct Offer { let sessionID, sdp, codec: String }

    /// 发 offer 并核对主机签名。不动窗口现在的画面。
    private func negotiate(_ peer: Receiver, host: Host, api: HostAPI, target: Display) async throws -> Offer {
        let codecChoice = codec.indexOfSelectedItem
        let qualityChoice = quality.indexOfSelectedItem
        let bitrateCap = caps[bitrate.indexOfSelectedItem]
        let audio = sound.state == .on
        let selectedRate = [0, 30, 60, 90, 120][fps.indexOfSelectedItem]
        let rate = selectedRate == 0 ? automaticRate(target) : selectedRate
        let hevc = host.codecs?.contains("H265") == true && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        let preferred = [hevc ? "H265" : "H264", "H265", "H264"][codecChoice]
        let localIP = api.origin.scheme == "http" ? owner?.lanInterfaceIP(api.origin.host ?? "") : nil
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
        mySessions.insert(answer.sessionID)
        try api.verifyHostIdentity(sessionID: answer.sessionID,
                                   offerSDP: sdp,
                                   answerSDP: answer.sdp,
                                   signature: offerResponse.headers["x-tailremote-host-signature"],
                                   requestNonce: offerResponse.requestNonce)
        return Offer(sessionID: answer.sessionID, sdp: answer.sdp, codec: answer.sdp.contains(" H265/90000") ? "H.265" : "H.264")
    }

    /// 让窗口改用这个接收端。
    private func install(_ peer: Receiver, host: Host, api: HostAPI) {
        receiver = peer
        desktop.input.inputFeatures = api.inputFeatures
        desktop.input.macOSHost = host.platform == "macos" || host.platform == "darwin"
        desktop.input.acceptsText = host.platform != "linux"
        desktop.input.send = { [weak peer] data, hover in peer?.send(data, hover: hover) }
        peer.display(on: desktop)
        peer.onFailure = { [weak self, weak peer] error in
            guard let self, let peer, self.receiver === peer else { return }
            self.failed(error)
        }
        // 剪贴板等请求被拒时当场断开，不等画面超时。
        api.onRevoked = { [weak self, weak peer] in
            DispatchQueue.main.async {
                guard let self, let peer, self.receiver === peer, self.live else { return }
                self.failed(ViewerError.revoked.message)
            }
        }
        peer.onCursor = { [weak self] name in self?.desktop.remoteCursor = name }
        peer.onInputSourceUnavailable = { [weak self, weak peer] in
            guard let self, let peer, self.receiver === peer else { return }
            self.setState("远端无法切换，请检查输入法、辅助功能和安全输入状态")
        }
        peer.onWindowDisplay = { [weak self, weak peer] id in
            guard let self, let peer, self.receiver === peer else { return }
            self.followWindow(to: id)
        }
    }

    /// 接上协商好的会话，等画面。
    private func accept(_ offer: Offer, _ peer: Receiver) async throws {
        sessionID = offer.sessionID
        peer.onReady = { [weak self] in self?.connected(offer.codec) }
        watchdog = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self, weak peer] _ in
            Task { @MainActor [weak self, weak peer] in
                guard let peer, self?.receiver === peer, !peer.ready else { return }
                self?.failed("未收到画面或输入通道未就绪，请检查 UDP 网络或尝试切换编码。")
            }
        }
        try await peer.apply(offer.sdp)
    }

    private func failed(_ message: String) {
        if moving { lostWhileMoving = true } // 换线路时主机会先放掉旧会话
        else if message == Receiver.replaced { giveUp(ViewerError(message)) }
        else if message == ViewerError.revoked.message { giveUp(.revoked) }
        else if live && trusted { reconnect() }
        else if lostAt != nil { _ = dropRoute(); reconnect() }
        else { lose(ViewerError(message), route: true) }
    }
    static func reverseControl(_ name: String?) -> String {
        "「\(name?.isEmpty == false ? name! : "对方")」正在控制这台 Mac，不能再反过来控制它，否则画面会无限嵌套。请先在对方断开。"
    }
    private func connected(_ actual: String) {
        watchdog?.invalidate()
        form.isHidden = true
        desktop.isHidden = false
        chrome.isHidden = false
        stage.isHidden = true
        live = true
        (lostAt, attempt) = (nil, 0)
        movedTo = nil
        note {
            $0.name = targetName
            $0.platform = host?.platform
            $0.lastConnected = Date()
            $0.settings = currentSettings
            $0.screens = host?.displays.map { .init(id: $0.id, name: $0.name) }
        }
        streamCodec = actual
        link = nil
        updateMuteButton()
        updateMicButton()
        clipboard = api.map { ClipboardSync(api: $0) }
        desktop.controlChanged = { [weak self] on in
            self?.updateMic(controlling: on)
            guard let self, let clipboard = self.clipboard else { return }
            let enabled = self.clipboardBox.state == .on
            if on { clipboard.push(enabled: enabled) } else if enabled { clipboard.pull() }
        }
        desktop.clipboardKey = { [weak self] pasting in
            guard let self, self.clipboardBox.state == .on else { return nil }
            return self.clipboard?.settle(pasting: pasting)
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
        renderStats()
        scheduleResize()
        watchLAN()
        offerPairing()
        if let unremembered { notice(unremembered) }
        unremembered = nil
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

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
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
