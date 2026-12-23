import AppKit
import QuartzCore

#if CC_UNIFIED
import CCViewer

// MARK: - CC 远程 3.0 双栏工作台组件（仅统一版）
//
// 视觉语言统一为“墨与纸”：
// - 选中 = 一张白纸片 + 发丝线 + 左侧墨色短签；悬停 = 极淡墨晕；按下 = 立即压暗。
// - 所有状态切换走 HubTheme.transition（0.14 s 缓出），减少动态效果时立即生效，没有常驻动画。

/// 侧栏设备项。选中时浮起为纸片，左缘一枚墨签；保留系统键盘焦点环和单选语义。
final class HubSidebarItem: HubActionControl {
    private let icon = NSImageView()
    private let titleLabel = HubTheme.makeLabel("", size: 13, weight: .medium)
    private let subtitleLabel = HubTheme.makeLabel("", size: 11, color: .secondaryLabelColor)
    private let dot = HubTheme.makeDot(size: 6, color: .systemGreen)
    private let marker = CALayer()
    private var dimmed = false

    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            customAccessibilityValue = isSelected ? 1 : 0
            refreshAppearance()
        }
    }

    init(onSelect: @escaping () -> Void) {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        tracksHover = true
        customAccessibilityRole = .radioButton
        customAccessibilityValue = 0
        focusRingCornerRadius = 10
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        onClick = onSelect

        marker.cornerRadius = 1.5
        marker.opacity = 0
        layer?.addSublayer(marker)

        // 长设备名取中间省略，保留开头和型号尾巴；完整名称见提示和读屏标签。
        titleLabel.lineBreakMode = .byTruncatingMiddle
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyDown
        icon.pinSize(width: 22, height: 20)
        let text = HubTheme.makeStack([titleLabel, subtitleLabel], orientation: .vertical, alignment: .leading, spacing: 1)
        let row = HubTheme.makeStack([icon, text, HubTheme.makeSpacer(priority: .init(1)), dot], orientation: .horizontal, alignment: .centerY, spacing: 9)
        addSubview(row)
        row.pinEdges(to: self, top: 6, leading: 11, bottom: 6, trailing: 11)
        heightAnchor.constraint(greaterThanOrEqualToConstant: 42).isActive = true

        onAppearance = { ctrl, dark, hovering in
            guard let item = ctrl as? HubSidebarItem, let layer = item.layer else { return }
            let selected = item.isSelected
            let bg: NSColor
            if selected {
                bg = HubTheme.sheet
            } else if hovering {
                bg = (dark ? NSColor.white : HubTheme.ink).withAlphaComponent(dark ? 0.06 : 0.05)
            } else {
                bg = .clear
            }
            layer.backgroundColor = bg.cgColor
            layer.borderWidth = selected ? (dark || HubTheme.increaseContrast ? 1 : 0.5) : 0
            layer.borderColor = HubTheme.hairline(dark: dark).cgColor
            // 只有浅色下的选中项带投影，其余行不开阴影，避免离屏渲染。
            layer.shadowColor = HubTheme.ink.withAlphaComponent(0.08).cgColor
            layer.shadowRadius = 3
            layer.shadowOffset = CGSize(width: 0, height: -1)
            layer.shadowOpacity = selected && !dark ? 1 : 0
            item.marker.backgroundColor = HubTheme.accent.cgColor
            item.marker.opacity = selected ? 1 : 0
            item.icon.contentTintColor = selected
                ? HubTheme.accent
                : (item.dimmed ? .tertiaryLabelColor : .secondaryLabelColor)
            item.titleLabel.textColor = item.dimmed && !selected ? .secondaryLabelColor : .labelColor
        }
    }

    required convenience init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 落在圆角之外的直边段，与描边留出 3pt 呼吸，避免贴边产生裁切感。
        marker.frame = CGRect(x: 4, y: (bounds.height - 16) / 2, width: 3, height: 16)
        CATransaction.commit()
    }

    func configure(symbol: String, title: String, subtitle: String, dot dotColor: NSColor?, dimmed: Bool = false) {
        self.dimmed = dimmed
        icon.image = HubTheme.symbolImage(symbol, size: 15, weight: .medium)
        titleLabel.stringValue = title
        subtitleLabel.stringValue = subtitle
        subtitleLabel.isHidden = subtitle.isEmpty
        dot.isHidden = dotColor == nil
        if let dotColor { dot.style = .fill(dotColor) }
        customAccessibilityLabel = subtitle.isEmpty ? title : "\(title)，\(subtitle)"
        toolTip = subtitle.isEmpty ? title : "\(title) · \(subtitle)"
        applyAppearance(animated: false)
    }
}

/// 设备卡片：墨色纸本上的等高线、一枚设备“印”、名称和连接按钮。只绘矢量与 SF Symbols，不读取壁纸或屏幕。
final class HubDevicePreview: NSView {
    enum Tone { case online, offline, neutral }

    static let size = NSSize(width: 592, height: 124)
    private static let sealSize: CGFloat = 72

    var tone: Tone = .neutral { didSet { if oldValue != tone { updateColors() } } }

    private let gradient = CAGradientLayer()
    private let glow = CAGradientLayer()
    private let contours = CAShapeLayer()
    private let seal = NSView()
    private let sealDisc = CAShapeLayer()
    private let sealRing = CAShapeLayer()
    private let symbolView = NSImageView()
    private let nameLabel = HubTheme.makeLabel("", size: 22, weight: .semibold, color: HubTheme.lightWindowBg)
    private let detailLabel = HubTheme.makeLabel("", size: 12.5, color: NSColor.white.withAlphaComponent(0.78))
    private var identity: String?
    let connect = HubHeroButton()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 22
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        gradient.startPoint = CGPoint(x: 0, y: 0)
        gradient.endPoint = CGPoint(x: 1, y: 1)
        glow.type = .radial
        glow.startPoint = CGPoint(x: 0.95, y: 0.95)
        glow.endPoint = CGPoint(x: 1.6, y: -0.45)
        layer?.addSublayer(gradient)
        layer?.addSublayer(glow)

        // 右上一组等高线，左侧留白给设备印和名称；固定尺寸一次成形。
        let path = CGMutablePath()
        for i in 0..<16 {
            let d = CGFloat(i)
            path.move(to: CGPoint(x: 330 + 10 * d, y: 134))
            path.addCurve(to: CGPoint(x: 602, y: -40 + 9 * d),
                          control1: CGPoint(x: 500 + 3 * d, y: 96 - 3 * d),
                          control2: CGPoint(x: 400 + 8 * d, y: 6 + 5 * d))
        }
        contours.path = path
        contours.fillColor = nil
        contours.lineWidth = 0.8
        layer?.addSublayer(contours)
        pinSize(width: Self.size.width, height: Self.size.height)

        // 设备印：实心淡圆 + 外圈发丝环，符号居中。
        let s = Self.sealSize
        seal.wantsLayer = true
        seal.translatesAutoresizingMaskIntoConstraints = false
        seal.pinSize(width: s, height: s)
        sealDisc.path = CGPath(ellipseIn: CGRect(x: 8, y: 8, width: s - 16, height: s - 16), transform: nil)
        sealRing.path = CGPath(ellipseIn: CGRect(x: 0.5, y: 0.5, width: s - 1, height: s - 1), transform: nil)
        sealRing.fillColor = nil
        sealRing.lineWidth = 0.75
        seal.layer?.addSublayer(sealDisc)
        seal.layer?.addSublayer(sealRing)
        symbolView.translatesAutoresizingMaskIntoConstraints = false
        symbolView.imageScaling = .scaleProportionallyUpOrDown
        symbolView.setAccessibilityElement(false)
        seal.addSubview(symbolView)
        symbolView.pinCenter(in: seal)
        seal.setAccessibilityElement(false)

        nameLabel.lineBreakMode = .byTruncatingMiddle
        let text = HubTheme.makeStack([nameLabel, detailLabel], orientation: .vertical, alignment: .leading, spacing: 4)
        let stack = HubTheme.makeStack([seal, text, HubTheme.makeSpacer(priority: .init(1)), connect], orientation: .horizontal, alignment: .centerY, spacing: 18)
        addSubview(stack)
        stack.pinEdges(to: self, horizontal: 26, vertical: 0)
        setAccessibilityElement(false)
        updateColors()
    }

    required convenience init?(coder: NSCoder) { fatalError() }

    func configure(symbol: String, name: String, detail: String, tone: Tone) {
        // 只在切换到另一台设备或状态色变化时淡入，延迟等细节刷新不打扰。
        let next = "\(symbol)|\(name)|\(tone)"
        if let identity, identity != next, window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.18
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer?.add(fade, forKey: "identity")
        }
        identity = next
        symbolView.image = HubTheme.symbolImage(symbol, size: 30, weight: .light)
        nameLabel.stringValue = name
        nameLabel.toolTip = name
        detailLabel.stringValue = detail
        detailLabel.toolTip = detail
        detailLabel.isHidden = detail.isEmpty
        self.tone = tone
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        glow.frame = bounds
        contours.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func refreshColors() { updateColors() }

    private func updateColors() {
        let dark = HubTheme.isDark(effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let end: NSColor
            switch tone {
            case .online: end = NSColor(srgbRed: 0.17, green: 0.36, blue: 0.35, alpha: 1)
            case .offline: end = NSColor(white: 0.31, alpha: 1)
            case .neutral: end = HubTheme.ink
            }
            let accent = tone == .online ? HubTheme.jade : NSColor.white
            let highContrast = HubTheme.increaseContrast
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            gradient.colors = [NSColor(white: dark ? 0.07 : 0.11, alpha: 1).cgColor, end.cgColor]
            glow.colors = [accent.withAlphaComponent(0.14).cgColor, accent.withAlphaComponent(0).cgColor]
            contours.strokeColor = accent.withAlphaComponent(tone == .online ? 0.22 : 0.10).cgColor
            contours.isHidden = highContrast
            glow.isHidden = highContrast
            sealDisc.fillColor = accent.withAlphaComponent(highContrast ? 0.16 : 0.09).cgColor
            sealRing.strokeColor = accent.withAlphaComponent(highContrast ? 0.7 : 0.28).cgColor
            layer?.borderColor = NSColor.white.withAlphaComponent(highContrast ? 0.5 : (dark ? 0.08 : 0.04)).cgColor
            symbolView.contentTintColor = highContrast ? .white : accent
            detailLabel.textColor = NSColor.white.withAlphaComponent(highContrast ? 1 : 0.78)
            CATransaction.commit()
        }
    }
}

/// 设备卡片上的主按钮：深色卡片上的一张纸。
final class HubHeroButton: HubActionControl {
    private let label = HubTheme.makeLabel("", size: 14, weight: .semibold, color: HubTheme.ink)
    private var pressed = false { didSet { if pressed != oldValue { applyAppearance(animated: !pressed) } } }
    override var isEnabled: Bool { didSet { refreshAppearance() } }
    var title: String { label.stringValue }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        tracksHover = true
        focusRingCornerRadius = 12
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        addSubview(label)
        label.pinEdges(to: self, horizontal: 26, vertical: 12)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
        onAppearance = { control, _, hovering in
            guard let button = control as? HubHeroButton else { return }
            let alpha: CGFloat = !button.isEnabled ? 0.22 : button.pressed ? 0.82 : hovering ? 1 : 0.95
            button.layer?.backgroundColor = HubTheme.lightWindowBg.withAlphaComponent(alpha).cgColor
            button.label.textColor = button.isEnabled ? HubTheme.ink : NSColor.white.withAlphaComponent(0.75)
        }
    }
    required convenience init?(coder: NSCoder) { fatalError() }

    func configure(title: String, enabled: Bool, action: @escaping () -> Void) {
        label.stringValue = title
        customAccessibilityLabel = title
        onClick = action
        isEnabled = enabled
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let window else { return }
        pressed = true
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let inside = bounds.contains(convert(next.locationInWindow, from: nil))
            if next.type == .leftMouseUp {
                pressed = false
                if inside && isEnabled { performPrimaryAction() }
                break
            }
            pressed = inside
        }
    }
}

/// 每台电脑自己的设置。画质、显示器、声音放外面，其余收进「高级设置」。
@MainActor
final class HubHostSettings: NSObject {
    let view = HubTheme.makeCard(cornerRadius: 14, hasShadow: false)
    private let quality = NSSegmentedControl(labels: HostSettings.Quality.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let display = NSPopUpButton(), fps = NSPopUpButton(), codec = NSPopUpButton(), bitrate = NSPopUpButton()
    private let sound = NSSwitch()
    private let inputs = InputPref.allCases.map { ($0, NSSwitch()) }
    private let advanced = HubTheme.makeStack(orientation: .vertical, alignment: .width, spacing: 0)
    private let disclosure = NSButton(title: "高级设置", target: nil, action: nil)
    private(set) var origin: String?
    private var screens: [KnownHost.Screen] = []

    override init() {
        super.init()
        for popup in [display, fps, codec, bitrate] { popup.target = self; popup.action = #selector(changed) }
        quality.target = self
        quality.action = #selector(changed)
        sound.target = self
        sound.action = #selector(changed)
        for (i, q) in HostSettings.Quality.allCases.enumerated() { quality.setToolTip(q.hint, forSegment: i) }
        fps.addItems(withTitles: HostSettings.rateTitles)
        codec.addItems(withTitles: HostSettings.codecTitles)
        bitrate.addItems(withTitles: HostSettings.capTitles)
        for (_, control) in inputs { control.target = self; control.action = #selector(inputChanged(_:)) }

        disclosure.setButtonType(.pushOnPushOff)
        disclosure.isBordered = false
        disclosure.imagePosition = .imageLeading
        disclosure.contentTintColor = .secondaryLabelColor
        disclosure.font = .systemFont(ofSize: 12.5)
        disclosure.target = self
        disclosure.action = #selector(toggleAdvanced)
        disclosure.translatesAutoresizingMaskIntoConstraints = false
        let fold = NSView()
        fold.translatesAutoresizingMaskIntoConstraints = false
        fold.addSubview(disclosure)
        NSLayoutConstraint.activate([disclosure.leadingAnchor.constraint(equalTo: fold.leadingAnchor), disclosure.centerYAnchor.constraint(equalTo: fold.centerYAnchor),
                                     fold.heightAnchor.constraint(equalToConstant: 42)])

        let common = HubTheme.makeLabel("下面几项对所有电脑生效", size: 11.5, weight: .semibold, color: .secondaryLabelColor)
        let commonRow = NSView()
        commonRow.translatesAutoresizingMaskIntoConstraints = false
        commonRow.addSubview(common)
        common.pinEdges(to: commonRow, top: 14, leading: 0, bottom: 4, trailing: 0)
        let rows = [Self.row("帧率", nil, fps), Self.row("编码", nil, codec), Self.row("码率上限", nil, bitrate), commonRow]
            + inputs.map { Self.row($0.0.title, $0.0.help, $0.1) }
        rows.forEach { advanced.addArrangedSubview($0) }
        let list = HubTheme.makeStack([Self.row("画质", "网络慢选流畅，局域网选清晰", quality), HubTheme.makeDivider(), Self.row("显示器", nil, display), HubTheme.makeDivider(),
                                       Self.row("播放对方的声音", nil, sound), HubTheme.makeDivider(), fold, advanced], orientation: .vertical, alignment: .width)
        view.addSubview(list)
        list.pinEdges(to: view, horizontal: 16, vertical: 3)
        setAdvanced(false)
    }

    private static func row(_ title: String, _ note: String?, _ control: NSControl) -> NSView {
        let name = HubTheme.makeLabel(title, size: 13)
        var labels: [NSView] = [name]
        if let note { labels.append(HubTheme.makeLabel(note, size: 11.5, color: .secondaryLabelColor)) }
        let text = HubTheme.makeStack(labels, orientation: .vertical, alignment: .leading, spacing: 1)
        control.setAccessibilityLabel(title)
        control.toolTip = control.toolTip ?? note
        control.controlSize = .regular
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = HubTheme.makeStack([text, HubTheme.makeSpacer(priority: .init(1)), control], orientation: .horizontal, alignment: .centerY, spacing: 12)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: note == nil ? 40 : 46).isActive = true
        return row
    }

    func show(_ origin: String?) {
        self.origin = origin
        view.isHidden = origin == nil
        guard let origin else { return }
        let known = HostBook.host(origin), s = known?.settings ?? HostSettings()
        quality.selectedSegment = HostSettings.Quality.allCases.firstIndex(of: s.quality) ?? 1
        fps.selectItem(at: HostSettings.rates.firstIndex(of: s.fps) ?? 0)
        codec.selectItem(at: HostSettings.codecs.firstIndex(of: s.codec) ?? 0)
        bitrate.selectItem(at: HostSettings.caps.firstIndex(of: s.bitrate) ?? 0)
        sound.state = s.sound ? .on : .off
        let next = known?.screens ?? []
        if next != screens || display.numberOfItems == 0 {
            screens = next
            display.removeAllItems()
            // 直接加菜单项：两块屏可能同名，addItem(withTitle:) 会去重。
            for title in ["主显示器"] + next.enumerated().map({ "\($0.offset + 1) · \($0.element.name)" }) {
                display.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
            }
        }
        display.selectItem(at: next.firstIndex { $0.id == s.displayID }.map { $0 + 1 } ?? 0)
        display.isEnabled = !next.isEmpty
        display.toolTip = next.isEmpty ? "连上一次后可以选择" : nil
        for (pref, control) in inputs { control.state = pref.value ? .on : .off }
    }

    @objc private func changed() {
        guard let origin else { return }
        var s = HostSettings()
        s.quality = HostSettings.Quality.allCases[max(0, quality.selectedSegment)]
        s.fps = HostSettings.rates[fps.indexOfSelectedItem]
        s.codec = HostSettings.codecs[codec.indexOfSelectedItem]
        s.bitrate = HostSettings.caps[bitrate.indexOfSelectedItem]
        s.sound = sound.state == .on
        s.displayID = display.indexOfSelectedItem > 0 ? screens[display.indexOfSelectedItem - 1].id : nil
        HostBook.update(origin) { $0.settings = s }
    }

    @objc private func inputChanged(_ sender: NSSwitch) {
        guard let pref = inputs.first(where: { $0.1 === sender })?.0 else { return }
        pref.value = sender.state == .on
        if pref == .systemKeys, sender.state == .on {
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        }
    }

    @objc private func toggleAdvanced() { setAdvanced(disclosure.state == .on) }
    func setAdvanced(_ open: Bool) {
        disclosure.state = open ? .on : .off
        advanced.isHidden = !open
        let image = HubTheme.symbolImage(open ? "chevron.down" : "chevron.right", size: 10, weight: .semibold)
        disclosure.image = image
        disclosure.alternateImage = image
        disclosure.setAccessibilityLabel(open ? "收起高级设置" : "展开高级设置")
    }
}

/// 右侧设备页：设备卡片、次要操作、说明和这台电脑的设置。
@MainActor
final class HubDeviceOverview {
    struct Action {
        let symbol: String
        let title: String
        var enabled = true
        let run: () -> Void
    }

    let view = NSView()
    let preview = HubDevicePreview()
    let settings = HubHostSettings()
    private let actionRow = HubTheme.makeStack(orientation: .horizontal, alignment: .centerY, spacing: 8)
    private var buttons: [ModernButton] = []
    private let noteLabel = HubTheme.makeLabel("", size: 12, color: .secondaryLabelColor, singleLine: false)
    private let settingsNote = HubTheme.makeLabel("只对这台电脑生效，会一直记住。正在连接时，请在远程画面的浮条里改。", size: 11.5, color: .secondaryLabelColor, singleLine: false)

    init() {
        view.translatesAutoresizingMaskIntoConstraints = false
        for label in [noteLabel, settingsNote] { label.preferredMaxLayoutWidth = HubDevicePreview.size.width }
        let stack = HubTheme.makeStack([preview, actionRow, noteLabel, settings.view, settingsNote], orientation: .vertical, alignment: .leading, spacing: 12)
        settings.view.widthAnchor.constraint(equalToConstant: HubDevicePreview.size.width).isActive = true
        stack.setCustomSpacing(8, after: settings.view)
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor)
        ])
    }

    func configure(symbol: String, name: String, detail: String, tone: HubDevicePreview.Tone, primary: Action, actions: [Action], note: String?, origin: String?) {
        preview.configure(symbol: symbol, name: name, detail: detail, tone: tone)
        preview.connect.configure(title: primary.title, enabled: primary.enabled, action: primary.run)
        // 按钮复用，状态刷新时不丢键盘焦点。
        while buttons.count < actions.count {
            let button = ModernButton(variant: .secondary, compact: true)
            buttons.append(button)
            actionRow.addArrangedSubview(button)
        }
        for (i, button) in buttons.enumerated() {
            button.isHidden = i >= actions.count
            guard i < actions.count else { continue }
            button.configure(title: actions[i].title, leadingSymbol: actions[i].symbol)
            button.isEnabled = actions[i].enabled
            button.onClick = actions[i].run
        }
        actionRow.isHidden = actions.isEmpty
        noteLabel.stringValue = note ?? ""
        noteLabel.isHidden = (note ?? "").isEmpty
        settings.show(origin)
        settingsNote.isHidden = origin == nil
    }
}
#endif
