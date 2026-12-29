import AppKit
#if CC_UNIFIED
import CCViewer
#endif

// MARK: - HubViewController

@MainActor
final class HubViewController: NSViewController {
    let model: HubViewModel
    private let onDesiredHeight: ((CGFloat) -> Void)?

    let rootView = ThemedView(
        frame: NSRect(x: 0, y: 0, width: HubTheme.windowWidth, height: HubTheme.initialHeight),
        translatesMask: true,
        style: .windowBackground
    )

    // Titlebar controls
    let titlebarTabsContainer = ThemedView(style: .fill(.labelColor, alpha: 0.06))
    var tailscaleTabBtn: ShareTabButton!
    var directTabBtn: ShareTabButton!
    let statusPill = ThemedView(pill: true)
    private let statusDot = HubTheme.makeDot(size: 7, color: .systemGreen)
    let statusLabel = HubTheme.makeLabel("", size: 12, weight: .semibold)

    // Scroll & body
    private let scrollView = NSScrollView()
    private let documentView = ThemedView(flipped: true)
    private let bodyStack = HubTheme.makeStack(orientation: .vertical, alignment: .width, spacing: HubTheme.sectionSpacing)

    #if CC_UNIFIED
    private let remoteAddress = NSSecureTextField()
    private let remoteInputBox = ThemedView()
    private let remoteConnectButton = ModernButton(variant: .primary, compact: true, minWidth: 52, title: "连接")
    private var remoteEditing = false
    private let nearby = BonjourDiscovery.shared
    private let nearbyRows = HubTheme.makeStack(orientation: .vertical, alignment: .width, spacing: 2)
    private let nearbyHint = HubTheme.makeLabel(size: 11.5, color: .secondaryLabelColor, singleLine: false)

    // Two-column workbench
    enum WorkbenchSelection: Equatable { case peer(String), recent(String), nearby(String), share }
    private var selection: WorkbenchSelection?
    private let sidebar = ThemedView(style: .fill(HubTheme.sidebarPaper))
    private lazy var shareItem = HubSidebarItem { [weak self] in self?.select(.share) }
    private var peerItems: [String: HubSidebarItem] = [:]
    private var nearbyItems: [String: HubSidebarItem] = [:]
    private var renderedNearbyAddresses: [String] = []
    // 用口令、链接或 IP 连过的电脑
    private let recentRows = HubTheme.makeStack(orientation: .vertical, alignment: .width, spacing: 2)
    private var recentSection: NSView?
    private var recentItems: [String: HubSidebarItem] = [:]
    private var renderedRecents: [String] = []
    private var reach: [String: (reach: HostBook.Reach, route: String?)] = [:]
    private var reachTask: Task<Void, Never>?
    let overview = HubDeviceOverview()
    private let headerTitle = HubTheme.makeLabel("", size: 17, weight: .semibold)
    private let headerDetail = HubTheme.makeLabel("", size: 12, color: .secondaryLabelColor)
    private var shareSectionView: NSView?
    private var copiedNearbyAddress: String?
    #endif

    // Share section
    private let shareTitleLabel = HubTheme.makeLabel("", size: 12, weight: .semibold, color: .secondaryLabelColor)
    var permissionsBanner: PermissionsBanner!
    let shareCard = HubTheme.makeCard(cornerRadius: 14, hasShadow: true)
    let tailscaleCard = TailscaleShareCard()
    let directCard = DirectShareCard()
    let remembered = RememberedDevicesView()

    // Devices section
    private let devicesTitleLabel = HubTheme.makeLabel("", size: 12, weight: .semibold, color: .secondaryLabelColor)
    private let devicesSpinner = NSProgressIndicator()
    let emptyCard = HubTheme.makeCard(cornerRadius: 14, hasShadow: false)
    private let emptyIconView = NSImageView()
    private let emptyTitleLabel = HubTheme.makeLabel("", size: 14, weight: .semibold, singleLine: true)
    private let emptySubtitleLabel = HubTheme.makeLabel("", size: 12.5, color: .secondaryLabelColor, singleLine: false)
    private let emptyAICopyButton = ModernButton(variant: .secondary, compact: true, title: AppLanguage.shared.t("ai.copy"))
    let peersCard = HubTheme.makeCard(cornerRadius: 14, hasShadow: true)
    private let peersStack = HubTheme.makeStack(orientation: .vertical, alignment: .width, spacing: 0)

    // Footer
    private let footerBar = ThemedView(style: .footerBar)
    private let footerUpdateBox = NSView()
    private(set) var currentFooterUpdateView: NSView?
    private var lastFooterUpdaterState: AppUpdater.State?
    private var lastFooterLanguageCode: String?
    private var lastFooterAppVersion: String?
    private let displayErrorLabel = HubTheme.makeLabel("", size: 12, color: .systemRed)
    let remoteUnlockCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let launchAtLoginCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let autoUpdateCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)

    private var observers: [NSObjectProtocol] = []
    private var peerRowsByID: [String: PeerRow] = [:]
    private var renderedPeerIDs: [String] = []
    private var renderedState: HubState?

    init(model: HubViewModel, onDesiredHeight: ((CGFloat) -> Void)? = nil) {
        self.model = model
        self.onDesiredHeight = onDesiredHeight
        super.init(nibName: nil, bundle: nil)
    }

    required convenience init?(coder: NSCoder) { fatalError() }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    override func loadView() {
        self.view = rootView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildHierarchy()
        bindCallbacks()
        render(model.makeState(), force: true)
    }

    private func buildHierarchy() {
        rootView.onRefreshShortcut = { [weak self] in
            guard let self else { return }
            self.model.refreshPeers()
        }

        #if CC_UNIFIED
        // Left column first so the right pane can hang off its trailing edge.
        rootView.style = .fill(HubTheme.paper)
        footerBar.style = .fill(.clear)
        let sidebarView = makeSidebar()
        rootView.addSubview(sidebarView)
        NSLayoutConstraint.activate([
            sidebarView.topAnchor.constraint(equalTo: rootView.topAnchor),
            sidebarView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            sidebarView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            sidebarView.widthAnchor.constraint(equalToConstant: HubTheme.sidebarWidth)
        ])
        let paneLeading = sidebarView.trailingAnchor
        #else
        let paneLeading = rootView.leadingAnchor
        #endif

        // 1. Titlebar (classic: 44 pt = 6 pt top padding + 36 pt bar; workbench: 52 pt header)
        let titlebarContainer = NSView()
        titlebarContainer.translatesAutoresizingMaskIntoConstraints = false
        let titlebarBar = NSView()
        titlebarBar.translatesAutoresizingMaskIntoConstraints = false
        titlebarContainer.addSubview(titlebarBar)
        rootView.addSubview(titlebarContainer)

        tailscaleTabBtn = ShareTabButton(title: "Tailscale") { [weak self] in self?.model.shareTab = .tailscale }
        directTabBtn = ShareTabButton(title: "LAN / VPN") { [weak self] in self?.model.shareTab = .direct }
        titlebarTabsContainer.layer?.cornerRadius = 8
        titlebarTabsContainer.layer?.cornerCurve = .continuous
        let tabsStack = HubTheme.makeStack([tailscaleTabBtn.control, directTabBtn.control], orientation: .horizontal, alignment: .centerY, spacing: 2)
        titlebarTabsContainer.addSubview(tabsStack)
        tabsStack.pinEdges(to: titlebarTabsContainer, inset: 2)

        // Status pill
        #if CC_UNIFIED
        let localLabel = HubTheme.makeLabel("本机", size: 12, weight: .medium, color: .secondaryLabelColor)
        // 本机状态优先完整显示，长设备名只在标题里省略，不挤占状态。
        for label in [localLabel, statusLabel] {
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            label.setContentHuggingPriority(.required, for: .horizontal)
        }
        let statusStack = HubTheme.makeStack([statusDot, localLabel, statusLabel], orientation: .horizontal, alignment: .centerY, spacing: 5)
        #else
        let statusStack = HubTheme.makeStack([statusDot, statusLabel], orientation: .horizontal, alignment: .centerY, spacing: 6)
        #endif
        statusPill.addSubview(statusStack)
        statusStack.pinEdges(to: statusPill, horizontal: 10, vertical: 5)

        #if CC_UNIFIED
        headerTitle.lineBreakMode = .byTruncatingMiddle
        let titlebarCenter = HubTheme.makeStack([headerTitle, headerDetail], orientation: .vertical, alignment: .leading, spacing: 1)
        statusPill.toolTip = "本机共享状态"
        #else
        let titlebarCenter = titlebarTabsContainer
        #endif
        titlebarBar.addSubview(titlebarCenter)
        titlebarBar.addSubview(statusPill)

        NSLayoutConstraint.activate([
            titlebarContainer.topAnchor.constraint(equalTo: rootView.topAnchor),
            titlebarContainer.leadingAnchor.constraint(equalTo: paneLeading),
            titlebarContainer.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            titlebarContainer.heightAnchor.constraint(equalToConstant: HubTheme.titlebarHeight),

            titlebarBar.topAnchor.constraint(equalTo: titlebarContainer.topAnchor, constant: 6),
            titlebarBar.leadingAnchor.constraint(equalTo: titlebarContainer.leadingAnchor),
            titlebarBar.trailingAnchor.constraint(equalTo: titlebarContainer.trailingAnchor),
            titlebarBar.heightAnchor.constraint(equalToConstant: HubTheme.titlebarHeight - 8),

            titlebarCenter.centerYAnchor.constraint(equalTo: titlebarBar.centerYAnchor),

            statusPill.leadingAnchor.constraint(greaterThanOrEqualTo: titlebarCenter.trailingAnchor, constant: 8),
            statusPill.trailingAnchor.constraint(equalTo: titlebarBar.trailingAnchor, constant: -13),
            statusPill.centerYAnchor.constraint(equalTo: titlebarBar.centerYAnchor)
        ])
        #if CC_UNIFIED
        titlebarCenter.leadingAnchor.constraint(equalTo: titlebarBar.leadingAnchor, constant: 28).isActive = true
        #else
        titlebarCenter.centerXAnchor.constraint(equalTo: titlebarBar.centerXAnchor).isActive = true
        #endif

        // 2. ScrollView & Body
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.scrollerStyle = .overlay
        rootView.addSubview(scrollView)

        scrollView.documentView = documentView
        documentView.addSubview(bodyStack)
        documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor).isActive = true
        #if CC_UNIFIED
        bodyStack.pinEdges(to: documentView, top: 28, leading: 40, bottom: 24, trailing: 40)
        #else
        bodyStack.pinEdges(to: documentView, top: 10, leading: 18, bottom: 18, trailing: 18)
        #endif

        // Share section
        permissionsBanner = PermissionsBanner { [weak self] kind in self?.model.requestPermission(kind) }
        let shareCardContent = HubTheme.makeStack([tailscaleCard.view, directCard.view, remembered.view], orientation: .vertical, alignment: .width, spacing: 0)
        shareCard.addSubview(shareCardContent)
        shareCardContent.pinEdges(to: shareCard, inset: 16)

        #if CC_UNIFIED
        let shareHeader = HubTheme.makeSectionHeader(shareTitleLabel, symbol: "square.and.arrow.up", trailing: [titlebarTabsContainer])
        #else
        let shareHeader = shareTitleLabel
        #endif
        let shareSection = HubTheme.makeStack([shareHeader, permissionsBanner.view, shareCard], orientation: .vertical, alignment: .width, spacing: HubTheme.headerSpacing)

        // Devices section (classic: card list in the body; workbench: lives in the sidebar)
        devicesSpinner.style = .spinning
        devicesSpinner.controlSize = .mini
        devicesSpinner.translatesAutoresizingMaskIntoConstraints = false
        devicesSpinner.isHidden = true
        devicesTitleLabel.setContentHuggingPriority(.required, for: .horizontal)

        emptyIconView.translatesAutoresizingMaskIntoConstraints = false
        emptyIconView.contentTintColor = .secondaryLabelColor
        emptyIconView.setContentHuggingPriority(.required, for: .horizontal)
        emptyIconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        emptySubtitleLabel.preferredMaxLayoutWidth = 380
        emptyAICopyButton.isHidden = true
        emptyAICopyButton.onClick = { [weak self] in self?.model.copyTroubleshootingForAI(.discovery) }
        let emptyTextStack = HubTheme.makeStack([emptyTitleLabel, emptySubtitleLabel, emptyAICopyButton], orientation: .vertical, alignment: .leading, spacing: 6)
        let emptyRow = HubTheme.makeStack([emptyIconView, emptyTextStack], orientation: .horizontal, alignment: .centerY, spacing: 14)
        emptyCard.addSubview(emptyRow)
        peersCard.addSubview(peersStack)

        #if CC_UNIFIED
        emptyRow.pinEdges(to: emptyCard, horizontal: 10, vertical: 8)
        peersStack.pinEdges(to: peersCard)
        shareSectionView = shareSection
        bodyStack.addArrangedSubview(overview.view)
        bodyStack.addArrangedSubview(shareSection)
        #else
        emptyRow.pinEdges(to: emptyCard, inset: 16)
        peersStack.pinEdges(to: peersCard, inset: HubTheme.cardInset)
        let devicesHeader = HubTheme.makeStack([devicesTitleLabel, devicesSpinner, HubTheme.makeSpacer(priority: .init(1))], orientation: .horizontal, alignment: .centerY, spacing: 6)
        let devicesSection = HubTheme.makeStack([devicesHeader, emptyCard, peersCard], orientation: .vertical, alignment: .width, spacing: HubTheme.headerSpacing)
        bodyStack.addArrangedSubview(shareSection)
        bodyStack.addArrangedSubview(devicesSection)
        #endif

        // 3. Footer Divider & Footer Bar
        let footerDivider = HubTheme.makeDivider(alpha: 0.5)
        rootView.addSubview(footerDivider)
        rootView.addSubview(footerBar)

        footerUpdateBox.translatesAutoresizingMaskIntoConstraints = false
        footerUpdateBox.setContentHuggingPriority(.required, for: .horizontal)
        footerUpdateBox.setContentCompressionResistancePriority(.required, for: .horizontal)
        footerUpdateBox.pinSize(height: 24)

        displayErrorLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for (i, (cb, action)) in [(remoteUnlockCheckbox, #selector(toggleRemoteUnlock(_:))), (launchAtLoginCheckbox, #selector(toggleLaunchAtLogin(_:))),
                                  (autoUpdateCheckbox, #selector(toggleAutoUpdate(_:)))].enumerated() {
            cb.target = self
            cb.action = action
            cb.translatesAutoresizingMaskIntoConstraints = false
            cb.setContentHuggingPriority(.required, for: .horizontal)
            // 放不下时省略文字，不撑宽窗口（窗口保持尺寸的优先级是 500）。错误文字（250）先让，再从右往左压缩，
            // 每个至少留 60。优先级不能相同，否则有一个会被压到看不见。
            cb.setContentCompressionResistancePriority(.init(262 - Float(i)), for: .horizontal)
            cb.widthAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
        }

        let footerStack = HubTheme.makeStack([
            footerUpdateBox,
            displayErrorLabel,
            HubTheme.makeSpacer(),
            remoteUnlockCheckbox,
            launchAtLoginCheckbox,
            autoUpdateCheckbox
        ], orientation: .horizontal, alignment: .centerY, spacing: 12)
        footerBar.addSubview(footerStack)
        footerStack.pinEdges(to: footerBar, horizontal: 18, vertical: 12)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: titlebarContainer.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: paneLeading),
            scrollView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),

            footerDivider.leadingAnchor.constraint(equalTo: paneLeading),
            footerDivider.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: footerBar.topAnchor),

            footerBar.leadingAnchor.constraint(equalTo: paneLeading),
            footerBar.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            footerBar.bottomAnchor.constraint(equalTo: rootView.bottomAnchor)
        ])
    }

    #if CC_UNIFIED
    override func viewDidAppear() {
        super.viewDidAppear()
        guard !CommandLine.arguments.contains("--check") else { return }
        #if !TAILREMOTE_RELEASE_APP || TAILREMOTE_UI_TEST
        if UITestHarness.isEnabled(CommandLine.arguments) { return }
        #endif
        nearby.onChange = { [weak self] in self?.renderNearby() }
        nearby.startBrowsing()
        reachTask?.cancel()
        reachTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshReach()
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        nearby.stopBrowsing()
        reachTask?.cancel()
        reachTask = nil
    }

    /// 主面板开着时看看最近连过的电脑在不在线。
    private func refreshReach() async {
        await withTaskGroup(of: (String, (reach: HostBook.Reach, route: String?)?).self) { group in
            for host in recentHosts { group.addTask { (host.origin, await Routes.reach(host)) } }
            for await (origin, result) in group where !Task.isCancelled { reach[origin] = result }
        }
        if !Task.isCancelled { renderRecents() }
    }

    // MARK: Workbench — sidebar

    private func makeSidebarHeader(_ label: NSTextField, inline: [NSView] = [], trailing: [NSView]) -> NSView {
        label.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.setContentHuggingPriority(.required, for: .horizontal)
        let header = HubTheme.makeStack([label] + inline + [HubTheme.makeSpacer(priority: .init(1))] + trailing, orientation: .horizontal, alignment: .centerY, spacing: 6)
        header.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 2)
        header.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return header
    }

    private func makeQuickConnect() -> NSView {
        remoteAddress.placeholderString = "口令、链接或 IP"
        remoteAddress.setAccessibilityLabel("快速连接：六位访问口令、远程电脑链接或 IP 地址")
        remoteAddress.translatesAutoresizingMaskIntoConstraints = false
        remoteAddress.usesSingleLineMode = true
        remoteAddress.isBordered = false
        remoteAddress.drawsBackground = false
        remoteAddress.focusRingType = .none
        remoteAddress.font = NSFont.systemFont(ofSize: 12.5)
        remoteAddress.cell?.isScrollable = true
        remoteAddress.cell?.wraps = false
        remoteAddress.delegate = self
        remoteAddress.target = self
        remoteAddress.action = #selector(connectToRemote)

        // Input well: border turns accent while editing.
        let linkIcon = HubTheme.makeSymbolView("link", size: 11, weight: .semibold, tint: .tertiaryLabelColor)
        linkIcon.setContentHuggingPriority(.required, for: .horizontal)
        remoteInputBox.layer?.cornerRadius = 8
        remoteInputBox.layer?.cornerCurve = .continuous
        remoteInputBox.layer?.borderWidth = 1
        remoteInputBox.addSubview(linkIcon)
        remoteInputBox.addSubview(remoteAddress)
        remoteInputBox.pinSize(height: 28)
        remoteInputBox.setContentHuggingPriority(.defaultLow, for: .horizontal)
        remoteInputBox.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            linkIcon.leadingAnchor.constraint(equalTo: remoteInputBox.leadingAnchor, constant: 9),
            linkIcon.centerYAnchor.constraint(equalTo: remoteInputBox.centerYAnchor),
            remoteAddress.leadingAnchor.constraint(equalTo: linkIcon.trailingAnchor, constant: 6),
            remoteAddress.trailingAnchor.constraint(equalTo: remoteInputBox.trailingAnchor, constant: -8),
            remoteAddress.centerYAnchor.constraint(equalTo: remoteInputBox.centerYAnchor)
        ])
        remoteInputBox.onAppearance = { [weak self] box, dark in
            guard let layer = box.layer else { return }
            let editing = self?.remoteEditing == true
            HubTheme.transition(box) {
                layer.backgroundColor = HubTheme.sheet.cgColor
                layer.borderColor = editing
                    ? HubTheme.accent.withAlphaComponent(dark ? 0.75 : 0.65).cgColor
                    : HubTheme.hairline(dark: dark, emphasized: true).cgColor
                layer.borderWidth = editing ? 1.5 : 1
            }
            linkIcon.contentTintColor = editing ? HubTheme.accent : .tertiaryLabelColor
        }

        remoteConnectButton.onClick = { [weak self] in self?.connectToRemote() }
        remoteConnectButton.isEnabled = false
        let title = HubTheme.makeLabel("快速连接", size: 11.5, weight: .semibold, color: .secondaryLabelColor)
        let row = HubTheme.makeStack([remoteInputBox, remoteConnectButton], orientation: .horizontal, alignment: .centerY, spacing: 6)
        let stack = HubTheme.makeStack([title, row], orientation: .vertical, alignment: .width, spacing: 6)
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 0)
        return stack
    }

    private func makeSidebar() -> NSView {
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        let edge = ThemedView { line, dark in line.layer?.backgroundColor = HubTheme.hairline(dark: dark).cgColor }
        sidebar.addSubview(edge)
        edge.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            edge.topAnchor.constraint(equalTo: sidebar.topAnchor),
            edge.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            edge.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            edge.widthAnchor.constraint(equalToConstant: 1)
        ])

        // 品牌位于红绿灯下方：墨色方印 + 字标，沿用 CC 远程原有图形。
        let brandSeal = ThemedView(style: .fill(HubTheme.accent))
        brandSeal.layer?.cornerRadius = 7
        brandSeal.layer?.cornerCurve = .continuous
        brandSeal.pinSize(width: 26, height: 26)
        brandSeal.setAccessibilityElement(false)
        let brandIcon = HubTheme.makeSymbolView("rectangle.connected.to.line.below", size: 13, weight: .semibold, tint: HubTheme.onAccent)
        brandSeal.addSubview(brandIcon)
        brandIcon.pinCenter(in: brandSeal)
        let brandName = HubTheme.makeLabel("CC 远程", size: 15, weight: .semibold, color: HubTheme.accent)
        brandName.setContentCompressionResistancePriority(.required, for: .horizontal)
        let brand = HubTheme.makeStack([brandSeal, brandName], orientation: .horizontal, alignment: .centerY, spacing: 9)
        brand.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0)

        // 我的设备
        let refreshPeers = HubTheme.makeIconButton(symbol: "arrow.clockwise", help: "刷新我的设备（⌘R）")
        refreshPeers.onClick = { [weak self] in self?.model.refreshPeers() }
        let devicesHeader = makeSidebarHeader(devicesTitleLabel, inline: [devicesSpinner], trailing: [refreshPeers])
        for card in [peersCard, emptyCard] {
            card.style = .fill(.clear)
            card.layer?.borderWidth = 0
            card.layer?.shadowOpacity = 0
        }
        peersStack.spacing = 2
        emptyIconView.isHidden = true
        emptySubtitleLabel.preferredMaxLayoutWidth = HubTheme.sidebarWidth - 48
        emptyTitleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        emptySubtitleLabel.font = NSFont.systemFont(ofSize: 11.5)

        // 附近设备
        let nearbyTitle = HubTheme.makeLabel("附近设备", size: 11.5)
        let refreshNearby = HubTheme.makeIconButton(symbol: "arrow.clockwise", help: "重新查找附近设备")
        refreshNearby.onClick = { [weak self] in self?.refreshNearby() }
        let nearbyHeader = makeSidebarHeader(nearbyTitle, trailing: [refreshNearby])
        nearbyHint.stringValue = "正在查找局域网内的电脑…"
        nearbyHint.preferredMaxLayoutWidth = HubTheme.sidebarWidth - 48
        let hintBox = NSView()
        hintBox.translatesAutoresizingMaskIntoConstraints = false
        hintBox.addSubview(nearbyHint)
        nearbyHint.pinEdges(to: hintBox, top: 2, leading: 10, bottom: 4, trailing: 8)

        let recentHeader = makeSidebarHeader(HubTheme.makeLabel("最近连接", size: 11.5), trailing: [])
        let recentBox = HubTheme.makeStack([recentHeader, recentRows], orientation: .vertical, alignment: .width, spacing: 4)
        recentBox.isHidden = true
        recentSection = recentBox

        let list = HubTheme.makeStack([devicesHeader, emptyCard, peersCard, recentBox, nearbyHeader, nearbyRows, hintBox], orientation: .vertical, alignment: .width, spacing: 4)
        list.setCustomSpacing(18, after: peersCard)
        list.setCustomSpacing(18, after: emptyCard)
        list.setCustomSpacing(18, after: recentBox)

        let listDoc = ThemedView(flipped: true)
        listDoc.addSubview(list)
        list.pinEdges(to: listDoc, top: 0, leading: 0, bottom: 12, trailing: 0)
        let listScroll = NSScrollView()
        listScroll.translatesAutoresizingMaskIntoConstraints = false
        listScroll.drawsBackground = false
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.scrollerStyle = .overlay
        listScroll.borderType = .noBorder
        listScroll.documentView = listDoc
        listDoc.widthAnchor.constraint(equalTo: listScroll.contentView.widthAnchor).isActive = true

        let quick = makeQuickConnect()
        let bottomDivider = HubTheme.makeDivider(alpha: 0.6)
        for view in [brand, quick, listScroll, bottomDivider, shareItem] { sidebar.addSubview(view) }
        NSLayoutConstraint.activate([
            brand.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 46),
            brand.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 14),

            quick.topAnchor.constraint(equalTo: brand.bottomAnchor, constant: 16),
            quick.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
            quick.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -13),

            listScroll.topAnchor.constraint(equalTo: quick.bottomAnchor, constant: 16),
            listScroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 8),
            listScroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -9),
            listScroll.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor, constant: -8),

            bottomDivider.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
            bottomDivider.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -13),
            bottomDivider.bottomAnchor.constraint(equalTo: shareItem.topAnchor, constant: -8),

            shareItem.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 8),
            shareItem.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -9),
            shareItem.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -12)
        ])
        return sidebar
    }

    private func refreshNearby() {
        guard nearby.onChange != nil else { return }
        nearby.refresh()
    }

    // 同一台 Mac 同时在 Tailscale 列表和 Bonjour 中出现时只保留前者：免口令，同一局域网时 Tailscale 也走直连。
    private var nearbyDevices: [NearbyMac] {
        let lanIPs = Set((renderedState?.peers ?? []).filter(\.available).flatMap { $0.lan.map(\.ip) })
        let known = HostBook.recents
        // 主机自己报的地址以后可能分给别的电脑，名称也一样才算同一台。
        return nearby.devices.filter { device in
            let origin = "http://" + device.address
            return !lanIPs.contains(device.host) && !known.contains { $0.used.contains(origin) || $0.name == device.name && $0.origins.contains(origin) }
        }
    }

    /// Tailscale 列表里已有的设备不重复列出。那边离线、但还有别的地址可试的留着。
    private var recentHosts: [KnownHost] {
        let peers = renderedState?.peers ?? []
        func hosts(_ list: [DesktopPeer]) -> Set<String> { Set(list.compactMap { $0.url?.host?.lowercased() }) }
        let all = hosts(peers), online = hosts(peers.filter(\.available))
        return Array(HostBook.recents.filter { host in
            let used = host.used.map { URL(string: $0)?.host ?? "" }
            return !used.contains(where: online.contains) && !used.allSatisfy(all.contains)
        }.prefix(8))
    }

    private func recentStatus(_ host: KnownHost) -> (text: String, color: NSColor?, online: Bool) {
        let paired = host.paired == true ? "已记住" : nil
        let found = reach[host.origin]
        switch found?.reach {
        case .online(let ms): return (["在线", found?.route, ms.map { "\($0) ms" }, paired].compactMap { $0 }.joined(separator: " · "), .systemGreen, true)
        case .offline: return (["没有响应", paired].compactMap { $0 }.joined(separator: " · "), NSColor.secondaryLabelColor.withAlphaComponent(0.5), false)
        case nil:
            let last = host.lastConnected.map { AppLanguage.shared.relativeTime(from: $0) }
            return ([last, paired].compactMap { $0 }.joined(separator: " · "), nil, true)
        }
    }

    private static func symbol(platform: String?) -> String {
        switch platform {
        case "macos", "darwin": return "laptopcomputer"
        case "windows": return "pc"
        default: return "desktopcomputer"
        }
    }

    private func renderRecents() {
        let hosts = recentHosts, origins = hosts.map(\.origin)
        if origins != renderedRecents {
            for row in recentRows.arrangedSubviews {
                recentRows.removeArrangedSubview(row)
                row.removeFromSuperview()
            }
            var next: [String: HubSidebarItem] = [:]
            for origin in origins {
                let item = recentItems[origin] ?? HubSidebarItem { [weak self] in self?.select(.recent(origin)) }
                next[origin] = item
                recentRows.addArrangedSubview(item)
            }
            recentItems = next
            renderedRecents = origins
        }
        for host in hosts {
            let status = recentStatus(host)
            recentItems[host.origin]?.configure(symbol: Self.symbol(platform: host.platform), title: host.name, subtitle: status.text, dot: status.color, dimmed: !status.online)
        }
        recentSection?.isHidden = hosts.isEmpty
        renderNearby()
    }

    private func renderNearby() {
        let devices = nearbyDevices
        let addresses = devices.map(\.address)
        if addresses != renderedNearbyAddresses {
            for row in nearbyRows.arrangedSubviews {
                nearbyRows.removeArrangedSubview(row)
                row.removeFromSuperview()
            }
            var next: [String: HubSidebarItem] = [:]
            for device in devices {
                let address = device.address
                let item = nearbyItems[address] ?? HubSidebarItem { [weak self] in self?.select(.nearby(address)) }
                next[address] = item
                nearbyRows.addArrangedSubview(item)
            }
            nearbyItems = next
            renderedNearbyAddresses = addresses
        }
        for device in devices {
            nearbyItems[device.address]?.configure(symbol: "laptopcomputer", title: device.name, subtitle: device.address, dot: .systemGreen)
        }
        nearbyRows.isHidden = devices.isEmpty
        nearbyHint.stringValue = nearby.message
        renderWorkbench()
    }

    private func syncSidebarPeers(state: HubState, lang: AppLanguage) {
        let ids = state.peers.map(\.id)
        if ids != renderedPeerIDs {
            removeAllPeerStackSubviews()
            var next: [String: HubSidebarItem] = [:]
            for id in ids {
                let item = peerItems[id] ?? HubSidebarItem { [weak self] in self?.select(.peer(id)) }
                next[id] = item
                peersStack.addArrangedSubview(item)
            }
            peerItems = next
            renderedPeerIDs = ids
        }
        for peer in state.peers {
            let status = peerStatus(peer, state: state, lang: lang)
            peerItems[peer.id]?.configure(
                symbol: Self.deviceSymbol(peer),
                title: peer.name,
                subtitle: status.text,
                dot: status.color,
                dimmed: !peer.available
            )
        }
    }

    private static func deviceSymbol(_ peer: DesktopPeer) -> String {
        peer.deviceType == "desktop" ? "desktopcomputer" : "laptopcomputer"
    }

    /// Real status only: availability, viewing / incoming flags, measured latency and relay path when known.
    private func peerStatus(_ peer: DesktopPeer, state: HubState, lang: AppLanguage) -> (text: String, color: NSColor?) {
        if state.incomingPeerIDs.contains(peer.id) { return (lang.t("devices.controlling"), .systemBlue) }
        guard peer.available else {
            let text = peer.lastSeen.map { "\(lang.t("devices.offline")) · \(lang.relativeTime(from: $0))" } ?? lang.t("devices.offline")
            return (text, NSColor.secondaryLabelColor.withAlphaComponent(0.5))
        }
        var parts = [lang.t(peer.viewing ? "devices.connected" : "devices.online")]
        if let ms = peer.latencyMs { parts.append("\(ms) ms") }
        if peer.networkPath?.hasPrefix("relay:") == true { parts.append("DERP") }
        return (parts.joined(separator: " · "), peer.networkPath?.hasPrefix("relay:") == true ? .systemOrange : .systemGreen)
    }

    // MARK: Workbench — selection & right pane

    private func select(_ next: WorkbenchSelection) {
        selection = next
        renderWorkbench()
    }

    private func resolveSelection(_ state: HubState) {
        let devices = nearbyDevices
        switch selection {
        case .peer(let id) where state.peers.contains(where: { $0.id == id }): return
        case .recent(let origin) where renderedRecents.contains(origin): return
        case .nearby(let address) where devices.contains(where: { $0.address == address }): return
        case .share: return
        default:
            // 附近设备连过之后会移到最近连接里，同一台主机也可能换了地址，跟着选过去。
            let last: String?
            switch selection {
            case .nearby(let address): last = "http://" + address
            case .recent(let origin): last = origin
            default: last = nil
            }
            if let last, let host = recentHosts.first(where: { $0.used.contains(last) }), renderedRecents.contains(host.origin) { selection = .recent(host.origin); return }
            selection = state.peers.first.map { .peer($0.id) } ?? renderedRecents.first.map { .recent($0) } ?? devices.first.map { .nearby($0.address) }
        }
    }

    private func renderWorkbench() {
        guard let state = renderedState else { return }
        let lang = AppLanguage.shared
        resolveSelection(state)

        let permissionsReady = state.screenRecording && state.accessibility
        let hostOnline = (state.remoteURL != nil && state.networkError == nil) || (state.directEnabled && state.directError == nil)
        shareItem.configure(
            symbol: "square.and.arrow.up",
            title: "本机共享",
            subtitle: statusLabel.stringValue,
            dot: permissionsReady && hostOnline ? .systemGreen : .systemOrange
        )
        shareItem.isSelected = selection == .share
        for (id, item) in peerItems { item.isSelected = selection == .peer(id) }
        for (origin, item) in recentItems { item.isSelected = selection == .recent(origin) }
        for (address, item) in nearbyItems { item.isSelected = selection == .nearby(address) }

        let showShare = selection == .share
        shareSectionView?.isHidden = !showShare
        overview.view.isHidden = showShare

        switch selection {
        case .share:
            headerTitle.stringValue = "本机共享"
            headerDetail.stringValue = state.deviceName.isEmpty ? "让其他设备控制这台 Mac" : "\(state.deviceName) · 让其他设备控制这台 Mac"

        case .peer(let id):
            guard let peer = state.peers.first(where: { $0.id == id }) else { return }
            let status = peerStatus(peer, state: state, lang: lang)
            let connecting = state.connectingPeerIDs.contains(id)
            let waking = state.wakingPeerIDs.contains(id)
            let viewing = peer.available && peer.viewing && !state.incomingPeerIDs.contains(id)
            headerTitle.stringValue = "我的设备"
            headerDetail.stringValue = "通过 Tailscale 连接，不用口令"

            let primary: HubDeviceOverview.Action
            if peer.available {
                primary = .init(
                    symbol: "play.fill",
                    title: connecting ? "正在连接…" : lang.t(viewing ? "devices.show" : "devices.connect"),
                    enabled: !connecting
                ) { [weak self] in self?.model.connect(to: peer) }
            } else if peer.canWake {
                primary = .init(symbol: "power", title: waking ? "正在唤醒…" : lang.t("devices.wake"), enabled: !waking) { [weak self] in
                    self?.model.wake(peer: peer)
                }
            } else {
                primary = .init(symbol: "play.fill", title: lang.t("devices.connect"), enabled: false) {}
            }
            let copied = state.copiedPeerID == id
            let copy = HubDeviceOverview.Action(
                symbol: copied ? "checkmark" : "link",
                title: copied ? lang.t("share.copied") : "复制链接",
                enabled: peer.url != nil
            ) { [weak self] in self?.model.copyPeerURL(peer) }
            let note = peer.available ? nil : state.peerWakeFeedback[id].map(\.message)
            overview.configure(
                symbol: Self.deviceSymbol(peer),
                name: peer.name,
                detail: [status.text, peer.url?.host].compactMap { $0 }.joined(separator: " · "),
                tone: peer.available ? .online : .offline,
                primary: primary,
                actions: [copy],
                note: note,
                origin: peer.url.flatMap { HostBook.origin($0.absoluteString) }
            )

        case .recent(let origin):
            guard let host = recentHosts.first(where: { $0.origin == origin }) else { return }
            let status = recentStatus(host)
            headerTitle.stringValue = "最近连接"
            headerDetail.stringValue = host.paired == true ? "已记住，不用口令" : "连接时需要对方的访问口令"
            let address = origin.replacingOccurrences(of: "http://", with: "").replacingOccurrences(of: "https://", with: "")
            let copied = copiedNearbyAddress == address
            var actions = [HubDeviceOverview.Action(symbol: copied ? "checkmark" : "doc.on.doc", title: copied ? "已复制" : "复制地址") { [weak self] in
                self?.copyNearbyAddress(address)
            }]
            if host.paired == true {
                actions.append(.init(symbol: "lock.open", title: "忘记这台主机") { [weak self] in
                    self?.confirm("忘记这台主机？", "本机将删除配对密钥，下次连接需要口令。主机上的记录要在主机的「已记住的设备」里移除。", action: "忘记") { HostBook.forgetPairing(origin) }
                })
            }
            actions.append(.init(symbol: "trash", title: "删除记录") { [weak self] in
                self?.confirm("删除「\(host.name)」的记录？", "名称和这台电脑的设置会从列表里移除。\(host.paired == true ? "主机仍记得这台 Mac，下次连接不用口令。" : "")", action: "删除") { HostBook.remove(origin) }
            })
            overview.configure(
                symbol: Self.symbol(platform: host.platform),
                name: host.name,
                detail: [status.text, address].joined(separator: " · "),
                tone: status.online ? .online : .offline,
                primary: .init(symbol: "play.fill", title: lang.t("devices.connect")) {
                    NotificationCenter.default.post(name: Notification.Name("CCRemoteConnect"), object: origin)
                },
                actions: actions,
                note: nil,
                origin: origin
            )

        case .nearby(let address):
            guard let device = nearbyDevices.first(where: { $0.address == address }) else { return }
            headerTitle.stringValue = "附近设备"
            headerDetail.stringValue = "同一局域网，连接时需要对方的访问口令"
            let copied = copiedNearbyAddress == address
            overview.configure(
                symbol: "laptopcomputer",
                name: device.name,
                detail: "局域网 · \(address)",
                tone: .online,
                primary: .init(symbol: "play.fill", title: "连接") { [weak self] in self?.nearby.connect(device) },
                actions: [.init(symbol: copied ? "checkmark" : "doc.on.doc", title: copied ? "已复制" : "复制地址") { [weak self] in
                    self?.copyNearbyAddress(address)
                }],
                note: nearby.message,
                origin: HostBook.origin(address)
            )

        case nil:
            headerTitle.stringValue = "CC 远程"
            headerDetail.stringValue = "选择左侧设备，或使用快速连接"
            overview.configure(
                symbol: "display",
                name: "还没有可连接的设备",
                detail: "在左侧输入口令、分享链接或 IP",
                tone: .neutral,
                primary: .init(symbol: "link", title: "快速连接") { [weak self] in
                    guard let self else { return }
                    self.view.window?.makeFirstResponder(self.remoteAddress)
                },
                actions: [.init(symbol: "arrow.clockwise", title: "刷新") { [weak self] in
                    self?.model.refreshPeers()
                    self?.refreshNearby()
                }],
                note: nil,
                origin: nil
            )
        }
    }

    private func confirm(_ title: String, _ detail: String, action: String, _ run: @escaping () -> Void) {
        guard let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        alert.addButton(withTitle: action).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { if $0 == .alertSecondButtonReturn { run() } }
    }

    private func copyNearbyAddress(_ address: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(address, forType: .string)
        copiedNearbyAddress = address
        renderWorkbench()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self, self.copiedNearbyAddress == address else { return }
            self.copiedNearbyAddress = nil
            self.renderWorkbench()
        }
    }

    @objc private func connectToRemote() {
        let address = (remoteAddress.currentEditor()?.string ?? remoteAddress.stringValue)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else {
            remoteAddress.selectText(nil)
            return
        }
        remoteAddress.abortEditing()
        remoteAddress.stringValue = ""
        remoteConnectButton.isEnabled = false
        NotificationCenter.default.post(name: Notification.Name("CCRemoteConnect"), object: address)
    }
    #endif

    private func bindCallbacks() {
        tailscaleCard.onCopyLink = { [weak self] in self?.model.copyURL() }
        tailscaleCard.onCopyErrorForAI = { [weak self] in self?.model.copyTroubleshootingForAI(.tailscale) }

        directCard.onToggleEnabled = { [weak self] in self?.model.setDirectEnabled($0) }
        directCard.onSelectAddress = { [weak self] in self?.model.selectedDirectAddress = $0 }
        directCard.onCopyLink = { [weak self] in self?.model.copyDirectURL() }
        remembered.onRemove = { [weak self] in self?.model.removeDevice($0) }
        directCard.onRotateToken = { [weak self] in self?.model.rotateDirectToken() }
        directCard.onCopyErrorForAI = { [weak self] in self?.model.copyTroubleshootingForAI(.direct) }
        directCard.onSetPort = { [weak self] port, done in
            guard let self else { done(nil); return }
            self.model.setDirectPort(port, completion: done)
        }

        model.onChange = { [weak self] state in self?.render(state) }

        let langObs = NotificationCenter.default.addObserver(forName: AppLanguage.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.render(self.model.makeState())
            }
        }
        let updObs = NotificationCenter.default.addObserver(forName: AppUpdater.didChangeNotification, object: model.updater, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.render(self.model.makeState())
            }
        }
        // 系统“提高对比度”等显示选项改变时立即重绘，不等下一次悬停或数据刷新。
        let a11yObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rootView.refreshThemeTree() }
        }
        let pairingObs = NotificationCenter.default.addObserver(forName: .tailRemotePairingChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.render(self.model.makeState())
            }
        }
        observers = [langObs, updObs, a11yObs, pairingObs]
        #if CC_UNIFIED
        observers.append(NotificationCenter.default.addObserver(forName: HostBook.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.renderRecents() }
        })
        #endif
    }

    func render(_ state: HubState, force: Bool = false) {
        guard force || state != renderedState else { return }
        renderedState = state

        let lang = AppLanguage.shared
        let permissionsReady = state.screenRecording && state.accessibility

        // Titlebar tabs & right controls
        let tsActive = state.remoteURL != nil && state.networkError == nil
        let dnActive = state.directEnabled && state.directError == nil
        tailscaleTabBtn.update(selected: state.shareTab == .tailscale, active: tsActive)
        directTabBtn.update(selected: state.shareTab == .direct, active: dnActive)
        titlebarTabsContainer.isHidden = !permissionsReady

        let online = tsActive || dnActive
        let ready = online && permissionsReady
        statusLabel.stringValue = !online
            ? lang.t("status.offline")
            : (!permissionsReady
                ? lang.t("status.setupNeeded")
                : (state.connections > 0
                    ? lang.t("status.connected", ["count": "\(state.connections)"])
                    : lang.t("status.ready")))
        let statusColor: NSColor = ready ? .systemGreen : .systemOrange
        statusLabel.textColor = ready ? .labelColor : .systemOrange
        statusDot.style = .fill(statusColor)
        statusPill.style = .fill(statusColor, alpha: 0.11)

        // Share section
        #if CC_UNIFIED
        shareTitleLabel.stringValue = lang.resolvedCode == "zh-Hans" ? "共享本机" : lang.t("share.title")
        #else
        shareTitleLabel.stringValue = lang.t("share.title")
        #endif
        permissionsBanner.view.isHidden = permissionsReady
        shareCard.isHidden = !permissionsReady
        if !permissionsReady {
            directCard.closePortPopover()
            permissionsBanner.update(state: state, lang: lang)
        } else {
            let showTailscale = state.shareTab == .tailscale
            tailscaleCard.view.isHidden = !showTailscale
            directCard.view.isHidden = showTailscale
            if showTailscale {
                directCard.closePortPopover()
                tailscaleCard.update(state: state, lang: lang)
            } else {
                directCard.update(state: state, lang: lang)
            }
            remembered.update(devices: state.rememberedDevices,
                              passcode: showTailscale && state.directEnabled ? DirectNetworkConfig.displayCode(state.directToken) : nil)
        }

        // Devices section
        #if CC_UNIFIED
        devicesTitleLabel.stringValue = lang.resolvedCode == "zh-Hans" ? "我的设备" : lang.t("devices.title")
        #else
        devicesTitleLabel.stringValue = lang.t("devices.title")
        #endif
        let showSpinner = state.discovering && state.peers.isEmpty
        devicesSpinner.isHidden = !showSpinner
        if showSpinner { devicesSpinner.startAnimation(nil) } else { devicesSpinner.stopAnimation(nil) }

        if let error = state.discoveryError, state.peers.isEmpty {
            emptyCard.isHidden = false
            peersCard.isHidden = true
            clearPeerRowsIfNeeded()
            let showAI = !AITroubleshoot.isSimpleTailscalePrerequisite(error)
            let tunRequired = error == TSAccess.AccessError.tunRequired.errorDescription
            emptyIconView.image = HubTheme.symbolImage("wifi.exclamationmark", size: 22, weight: .regular)
            emptyTitleLabel.stringValue = lang.t("devices.errorTitle")
            emptySubtitleLabel.stringValue = tunRequired
                ? lang.t("tailscale.tunRequired")
                : (showAI ? lang.t("ai.tailscaleFailed") : error)
            emptyAICopyButton.isHidden = !showAI
            if showAI {
                configureAICopyButton(emptyAICopyButton, copied: state.aiCopiedTarget == .discovery, lang: lang)
            }
        } else if state.peers.isEmpty {
            emptyCard.isHidden = false
            peersCard.isHidden = true
            clearPeerRowsIfNeeded()
            emptyIconView.image = HubTheme.symbolImage("laptopcomputer.and.iphone", size: 22, weight: .regular)
            emptyTitleLabel.stringValue = state.discovering ? lang.t("devices.looking") : lang.t("devices.emptyTitle")
            emptySubtitleLabel.stringValue = lang.t("devices.emptySub")
            emptyAICopyButton.isHidden = true
        } else {
            emptyCard.isHidden = true
            peersCard.isHidden = false
            #if CC_UNIFIED
            syncSidebarPeers(state: state, lang: lang)
            #else
            syncPeerRows(state: state, lang: lang)
            #endif
        }

        // Footer
        updateFooterUpdaterControl(state: state, lang: lang)
        displayErrorLabel.stringValue = state.displayError ?? ""
        displayErrorLabel.isHidden = (state.displayError == nil)

        let truncating = NSMutableParagraphStyle()
        truncating.lineBreakMode = .byTruncatingTail
        let checkboxAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: truncating
        ]
        remoteUnlockCheckbox.attributedTitle = NSAttributedString(string: lang.t("footer.remoteUnlock"), attributes: checkboxAttrs)
        remoteUnlockCheckbox.state = state.lockScreenAccess ? .on : .off
        remoteUnlockCheckbox.toolTip = lang.t("footer.remoteUnlock") + "\n" + lang.t("footer.remoteUnlockHelp")

        launchAtLoginCheckbox.attributedTitle = NSAttributedString(string: lang.t("footer.launchAtLogin"), attributes: checkboxAttrs)
        launchAtLoginCheckbox.state = state.launchAtLogin ? .on : .off
        launchAtLoginCheckbox.toolTip = launchAtLoginCheckbox.title
        autoUpdateCheckbox.attributedTitle = NSAttributedString(string: lang.t("footer.autoUpdate"), attributes: checkboxAttrs)
        autoUpdateCheckbox.state = model.updater.automaticChecks ? .on : .off
        autoUpdateCheckbox.toolTip = autoUpdateCheckbox.title
        autoUpdateCheckbox.isHidden = !model.updater.updatesEnabled

        #if CC_UNIFIED
        renderRecents()
        #endif
        notifyDesiredHeight()
    }

    private func makeFooterHoverControl(hoverTint: NSColor, hoverAlpha: CGFloat) -> HubActionControl {
        let btn = HubActionControl()
        btn.wantsLayer = true
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.tracksHover = true
        btn.focusRingCornerRadius = 6
        btn.layer?.cornerRadius = 6
        btn.layer?.cornerCurve = .continuous
        btn.hoverFill = (hoverTint, 0, hoverAlpha)
        return btn
    }

    private func makeFooterIconButton(symbol: String, size: CGFloat, tint: NSColor, tooltip: String, a11y: String, onClick: @escaping () -> Void) -> NSView {
        let btn = makeFooterHoverControl(hoverTint: tint, hoverAlpha: 0.12)
        let icon = HubTheme.makeSymbolView(symbol, size: size, weight: .semibold, tint: tint)
        btn.addSubview(icon)
        btn.pinSize(width: 24, height: 22)
        icon.pinCenter(in: btn)
        btn.toolTip = tooltip
        btn.customAccessibilityLabel = a11y
        btn.onClick = onClick
        return btn
    }

    private func makeFooterSpinnerBox(tooltip: String) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        let sp = NSProgressIndicator()
        sp.style = .spinning
        sp.controlSize = .small
        sp.translatesAutoresizingMaskIntoConstraints = false
        sp.startAnimation(nil)
        box.addSubview(sp)
        box.toolTip = tooltip
        box.pinSize(width: 22, height: 22)
        sp.pinCenter(in: box)
        return box
    }

    private func updateFooterUpdaterControl(state: HubState, lang: AppLanguage) {
        if lastFooterUpdaterState == state.updaterState,
           lastFooterLanguageCode == state.languageCode,
           lastFooterAppVersion == state.appVersion,
           currentFooterUpdateView != nil {
            return
        }

        if case .downloading(let version, let progress) = state.updaterState,
           case .downloading = lastFooterUpdaterState,
           let ring = currentFooterUpdateView as? CustomDrawView {
            ring.content = .progressRing(progress)
            ring.toolTip = lang.t("update.downloading", ["version": version, "pct": "\(Int(progress * 100))"])
            lastFooterUpdaterState = state.updaterState
            lastFooterLanguageCode = state.languageCode
            lastFooterAppVersion = state.appVersion
            return
        }

        currentFooterUpdateView?.removeFromSuperview()
        let next: NSView

        let updater = model.updater
        switch state.updaterState {
        case .available(let release):
            let text = lang.t("menu.updateAvailable", ["version": release.version])
            next = makeFooterIconButton(symbol: "arrow.up.circle.fill", size: 16, tint: HubTheme.accent, tooltip: text, a11y: text) {
                updater.presentAvailableUpdate(release)
            }
        case .downloading(let version, let progress):
            let ring = CustomDrawView(width: 23, height: 15, content: .progressRing(progress))
            ring.toolTip = lang.t("update.downloading", ["version": version, "pct": "\(Int(progress * 100))"])
            next = ring
        case .verifying:
            next = makeFooterSpinnerBox(tooltip: lang.t("update.verifying"))
        case .installing:
            next = makeFooterSpinnerBox(tooltip: lang.t("update.installing"))
        case .error(let message):
            let a11y = message.isEmpty ? lang.t("menu.checkUpdates") : message
            next = makeFooterIconButton(symbol: "exclamationmark.circle.fill", size: 15, tint: .systemOrange, tooltip: message, a11y: a11y) {
                updater.retryInstall()
            }
        case .idle, .checking:
            // 只显示版本号时用户不知道可以点，明确写出「检查更新」。
            let versionText = updater.updatesEnabled ? "v\(state.appVersion) · \(lang.t("footer.checkUpdates"))" : "v\(state.appVersion)"
            let versionLabel = HubTheme.makeLabel(versionText, size: 12, weight: .medium, monospaced: true, color: .secondaryLabelColor)
            versionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            guard updater.updatesEnabled else {
                next = versionLabel
                break
            }
            let btn = makeFooterHoverControl(hoverTint: .labelColor, hoverAlpha: 0.06)
            let stack = HubTheme.makeStack([versionLabel], orientation: .horizontal, alignment: .centerY, spacing: 5)
            if case .checking = state.updaterState {
                let sp = NSProgressIndicator()
                sp.style = .spinning
                sp.controlSize = .mini
                sp.startAnimation(nil)
                stack.addArrangedSubview(sp)
            }
            btn.addSubview(stack)
            stack.pinEdges(to: btn, horizontal: 6, vertical: 2)
            btn.hoverLabel = versionLabel
            btn.toolTip = lang.t("menu.checkUpdates")
            btn.customAccessibilityLabel = "v\(state.appVersion), \(lang.t("menu.checkUpdates"))"
            btn.onClick = { updater.checkForUpdates(manual: true) }
            next = btn
        }

        footerUpdateBox.addSubview(next)
        NSLayoutConstraint.activate([
            next.leadingAnchor.constraint(equalTo: footerUpdateBox.leadingAnchor),
            next.trailingAnchor.constraint(equalTo: footerUpdateBox.trailingAnchor),
            next.centerYAnchor.constraint(equalTo: footerUpdateBox.centerYAnchor)
        ])
        currentFooterUpdateView = next
        lastFooterUpdaterState = state.updaterState
        lastFooterLanguageCode = state.languageCode
        lastFooterAppVersion = state.appVersion
    }

    private func removeAllPeerStackSubviews() {
        for view in peersStack.arrangedSubviews {
            peersStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    private func clearPeerRowsIfNeeded() {
        guard !renderedPeerIDs.isEmpty else { return }
        removeAllPeerStackSubviews()
        peerRowsByID.removeAll()
        renderedPeerIDs.removeAll()
        #if CC_UNIFIED
        peerItems.removeAll()
        #endif
    }

    private func syncPeerRows(state: HubState, lang: AppLanguage) {
        let newIDs = state.peers.map(\.id)

        if newIDs != renderedPeerIDs {
            for id in Array(peerRowsByID.keys) where !newIDs.contains(id) {
                peerRowsByID.removeValue(forKey: id)
            }
            removeAllPeerStackSubviews()

            for (index, peer) in state.peers.enumerated() {
                if index > 0 {
                    peersStack.addArrangedSubview(HubTheme.makeDivider(alpha: 0.45, leadingInset: 58))
                }
                let row: PeerRow
                if let existing = peerRowsByID[peer.id] {
                    row = existing
                } else {
                    let created = PeerRow(
                        peer: peer,
                        incoming: state.incomingPeerIDs.contains(peer.id),
                        isConnecting: state.connectingPeerIDs.contains(peer.id),
                        isWaking: state.wakingPeerIDs.contains(peer.id),
                        wakeFeedback: state.peerWakeFeedback[peer.id],
                        copiedURL: state.copiedPeerID == peer.id,
                        onConnect: { [weak self] targetPeer in self?.model.connect(to: targetPeer) },
                        onWake: { [weak self] targetPeer in self?.model.wake(peer: targetPeer) },
                        onCopyURL: { [weak self] targetPeer in self?.model.copyPeerURL(targetPeer) },
                        onOpenTroubleshooting: { [weak self] in
                            guard let self else { return }
                            NSWorkspace.shared.open(self.troubleshootingURL())
                        }
                    )
                    peerRowsByID[peer.id] = created
                    row = created
                }
                peersStack.addArrangedSubview(row.view)
            }
            renderedPeerIDs = newIDs
        }

        for peer in state.peers {
            peerRowsByID[peer.id]?.update(
                peer: peer,
                incoming: state.incomingPeerIDs.contains(peer.id),
                isConnecting: state.connectingPeerIDs.contains(peer.id),
                isWaking: state.wakingPeerIDs.contains(peer.id),
                wakeFeedback: state.peerWakeFeedback[peer.id],
                copiedURL: state.copiedPeerID == peer.id,
                lang: lang
            )
        }
    }

    func naturalContentHeight() -> CGFloat {
        #if CC_UNIFIED
        // ponytail: the workbench scrolls inside a fixed 680 pt window instead of auto-fitting its content.
        return HubTheme.initialHeight
        #else
        rootView.layoutSubtreeIfNeeded()
        documentView.layoutSubtreeIfNeeded()
        let scrollContentHeight = documentView.fittingSize.height
        let footerHeight = max(44, footerBar.fittingSize.height + 1)
        return scrollContentHeight + HubTheme.titlebarHeight + footerHeight
        #endif
    }

    private func notifyDesiredHeight() {
        let desired = naturalContentHeight()
        if desired > 0 {
            onDesiredHeight?(desired)
        }
    }

    private func troubleshootingURL() -> URL {
        let map = [
            "zh-Hans": "/zh", "zh-Hant": "/zh-tw", "ja": "/ja", "ko": "/ko",
            "de": "/de", "fr": "/fr", "es": "/es", "pt": "/pt"
        ]
        let prefix = map[AppLanguage.shared.resolvedCode] ?? ""
        return URL(string: "https://tailremote.com\(prefix)/docs#troubleshooting")!
    }

    @objc private func toggleRemoteUnlock(_ sender: NSButton) {
        let desired = sender.state == .on
        render(model.makeState(), force: true)
        model.setLockScreenAccess(desired)
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSButton) {
        let desired = sender.state == .on
        render(model.makeState(), force: true)
        model.setLaunchAtLogin(desired)
    }

    @objc private func toggleAutoUpdate(_ sender: NSButton) {
        model.updater.automaticChecks = sender.state == .on
    }
}

#if CC_UNIFIED
extension HubViewController: NSTextFieldDelegate {
    func controlTextDidBeginEditing(_ obj: Notification) { setRemoteEditing(true) }
    func controlTextDidEndEditing(_ obj: Notification) { setRemoteEditing(false) }

    func controlTextDidChange(_ obj: Notification) {
        let text = remoteAddress.currentEditor()?.string ?? remoteAddress.stringValue
        remoteConnectButton.isEnabled = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func setRemoteEditing(_ editing: Bool) {
        remoteEditing = editing
        remoteInputBox.refreshAppearance()
    }
}
#endif
