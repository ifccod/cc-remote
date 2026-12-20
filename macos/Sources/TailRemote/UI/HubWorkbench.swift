import AppKit
import QuartzCore

#if CC_UNIFIED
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

/// 设备预览：墨色纸本上的等高线与一枚设备“印”。只绘矢量与 SF Symbols，不读取壁纸或屏幕。
final class HubDevicePreview: NSView {
    enum Tone { case online, offline, neutral }

    static let size = NSSize(width: 560, height: 236)
    private static let sealSize: CGFloat = 92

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

        // 左下、右上两组等高线，中央留白给设备印和名称；固定尺寸一次成形。
        let path = CGMutablePath()
        for i in 0..<21 {
            let d = CGFloat(i)
            path.move(to: CGPoint(x: -8, y: 58 + 7 * d))
            path.addCurve(to: CGPoint(x: 102 + 8 * d, y: -10),
                          control1: CGPoint(x: 62 + 3 * d, y: 83 + 4 * d),
                          control2: CGPoint(x: 34 + 7 * d, y: 2 + d))
            path.move(to: CGPoint(x: 314 + 9 * d, y: 246))
            path.addCurve(to: CGPoint(x: 570, y: 14 + 8 * d),
                          control1: CGPoint(x: 494 + 3 * d, y: 190 - 4 * d),
                          control2: CGPoint(x: 379 + 8 * d, y: 68 + 5 * d))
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

        nameLabel.alignment = .center
        nameLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.alignment = .center
        let stack = HubTheme.makeStack([seal, nameLabel, detailLabel], orientation: .vertical, alignment: .centerX, spacing: 5)
        stack.setCustomSpacing(14, after: seal)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            nameLabel.widthAnchor.constraint(lessThanOrEqualToConstant: Self.size.width - 64),
            detailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: Self.size.width - 64)
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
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
        symbolView.image = HubTheme.symbolImage(symbol, size: 40, weight: .light)
        nameLabel.stringValue = name
        nameLabel.toolTip = name
        detailLabel.stringValue = detail
        detailLabel.toolTip = detail
        detailLabel.isHidden = detail.isEmpty
        setAccessibilityLabel(detail.isEmpty ? name : "\(name)，\(detail)")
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

/// 预览下方的快捷操作砖：图标在上、文字在下。主操作为墨底，次操作为纸片。
final class HubActionTile: HubActionControl {
    static let size = NSSize(width: 128, height: 76)

    private let icon = NSImageView()
    private let titleLabel = HubTheme.makeLabel("", size: 12, weight: .medium)
    private(set) var isPrimary = false
    private var pressed = false {
        // 按下立即压暗，松开时再缓出回弹。
        didSet { if pressed != oldValue { applyAppearance(animated: !pressed) } }
    }

    override var isEnabled: Bool {
        didSet { refreshAppearance() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        tracksHover = true
        focusRingCornerRadius = 14
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        pinSize(width: Self.size.width, height: Self.size.height)

        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyDown
        titleLabel.alignment = .center
        let stack = HubTheme.makeStack([icon, titleLabel], orientation: .vertical, alignment: .centerX, spacing: 7)
        addSubview(stack)
        stack.pinCenter(in: self)
        titleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: Self.size.width - 16).isActive = true

        onAppearance = { ctrl, dark, hovering in
            guard let tile = ctrl as? HubActionTile, let layer = tile.layer else { return }
            let enabled = tile.isEnabled
            let active = enabled && hovering
            let pressed = enabled && tile.pressed
            let fg: NSColor
            if tile.isPrimary {
                let accent = HubTheme.accent
                let fill: NSColor
                if !enabled {
                    fill = NSColor.labelColor.withAlphaComponent(dark ? 0.12 : 0.07)
                } else if pressed {
                    fill = accent.blended(withFraction: 0.12, of: .black) ?? accent
                } else if active {
                    fill = accent.blended(withFraction: 0.08, of: .white) ?? accent
                } else {
                    fill = accent
                }
                layer.backgroundColor = fill.cgColor
                layer.borderColor = enabled ? NSColor.white.withAlphaComponent(dark ? 0.10 : 0.12).cgColor : HubTheme.hairline(dark: dark).cgColor
                layer.shadowColor = HubTheme.ink.withAlphaComponent(dark ? 0 : 0.20).cgColor
                fg = enabled ? HubTheme.onAccent : .secondaryLabelColor
            } else {
                let sheet = HubTheme.sheet
                let wash: CGFloat = pressed ? 0.09 : (active ? 0.04 : 0)
                let tintTo: NSColor = dark ? .white : HubTheme.ink
                layer.backgroundColor = (wash > 0 ? (sheet.blended(withFraction: wash, of: tintTo) ?? sheet) : sheet).cgColor
                layer.borderColor = HubTheme.hairline(dark: dark, emphasized: active).cgColor
                layer.shadowColor = HubTheme.ink.withAlphaComponent(dark ? 0 : 0.07).cgColor
                fg = enabled ? .labelColor : .tertiaryLabelColor
            }
            if HubTheme.increaseContrast {
                layer.borderColor = NSColor.labelColor.withAlphaComponent(0.65).cgColor
            }
            layer.shadowRadius = active ? 8 : 4
            layer.shadowOffset = CGSize(width: 0, height: active ? -3 : -1)
            layer.shadowOpacity = enabled && !pressed ? 1 : 0
            tile.icon.contentTintColor = tile.isPrimary ? fg : (enabled ? HubTheme.accent : .tertiaryLabelColor)
            tile.titleLabel.textColor = fg
        }
    }

    required convenience init?(coder: NSCoder) { fatalError() }

    func configure(symbol: String, title: String, primary: Bool, enabled: Bool, action: @escaping () -> Void) {
        isPrimary = primary
        icon.image = HubTheme.symbolImage(symbol, size: 19, weight: .medium)
        titleLabel.stringValue = title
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

/// 右侧设备概览：预览 + 至多四个真实快捷操作 + 可选说明。
@MainActor
final class HubDeviceOverview {
    struct Action {
        let symbol: String
        let title: String
        var primary = false
        var enabled = true
        let run: () -> Void
    }

    let view = NSView()
    let preview = HubDevicePreview()
    private let tiles = (0..<4).map { _ in HubActionTile() }
    private let noteLabel = HubTheme.makeLabel("", size: 12, color: .secondaryLabelColor, singleLine: false)

    init() {
        view.translatesAutoresizingMaskIntoConstraints = false
        let tileRow = HubTheme.makeStack(tiles, orientation: .horizontal, alignment: .centerY, spacing: 16)
        noteLabel.alignment = .center
        noteLabel.preferredMaxLayoutWidth = HubDevicePreview.size.width
        let stack = HubTheme.makeStack([preview, tileRow, noteLabel], orientation: .vertical, alignment: .centerX, spacing: 24)
        stack.setCustomSpacing(16, after: tileRow)
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor)
        ])
    }

    func configure(symbol: String, name: String, detail: String, tone: HubDevicePreview.Tone, actions: [Action], note: String?) {
        preview.configure(symbol: symbol, name: name, detail: detail, tone: tone)
        for (index, tile) in tiles.enumerated() {
            guard index < actions.count else { tile.isHidden = true; continue }
            let action = actions[index]
            tile.isHidden = false
            tile.configure(symbol: action.symbol, title: action.title, primary: action.primary, enabled: action.enabled, action: action.run)
        }
        noteLabel.stringValue = note ?? ""
        noteLabel.isHidden = (note ?? "").isEmpty
    }
}
#endif
