import AppKit
import QuartzCore

#if CC_UNIFIED
// MARK: - CC 远程 3.0 双栏工作台组件（仅统一版）

/// Selectable sidebar row: light-blue selection, hover tint, keyboard/VoiceOver accessible.
final class HubSidebarItem: HubActionControl {
    private let icon = NSImageView()
    private let titleLabel = HubTheme.makeLabel("", size: 13, weight: .medium)
    private let subtitleLabel = HubTheme.makeLabel("", size: 11, color: .secondaryLabelColor)
    private let dot = HubTheme.makeDot(size: 7, color: .systemGreen)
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
        focusRingCornerRadius = 8
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        onClick = onSelect

        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyDown
        icon.pinSize(width: 22, height: 20)
        let text = HubTheme.makeStack([titleLabel, subtitleLabel], orientation: .vertical, alignment: .leading, spacing: 1)
        let row = HubTheme.makeStack([icon, text, HubTheme.makeSpacer(priority: .init(1)), dot], orientation: .horizontal, alignment: .centerY, spacing: 9)
        addSubview(row)
        row.pinEdges(to: self, horizontal: 10, vertical: 6)
        heightAnchor.constraint(greaterThanOrEqualToConstant: 42).isActive = true

        onAppearance = { ctrl, dark, hovering in
            guard let item = ctrl as? HubSidebarItem, let layer = item.layer else { return }
            let bg: NSColor
            if item.isSelected {
                bg = NSColor.controlAccentColor.withAlphaComponent(dark ? 0.30 : 0.15)
            } else if hovering {
                bg = NSColor.labelColor.withAlphaComponent(dark ? 0.08 : 0.05)
            } else {
                bg = .clear
            }
            layer.backgroundColor = bg.cgColor
            item.icon.contentTintColor = item.isSelected
                ? .controlAccentColor
                : (item.dimmed ? .tertiaryLabelColor : .secondaryLabelColor)
            item.titleLabel.textColor = item.dimmed && !item.isSelected ? .secondaryLabelColor : .labelColor
        }
    }

    required convenience init?(coder: NSCoder) { fatalError() }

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
        refreshAppearance()
    }
}

/// Original gradient device preview. Draws only vectors + SF Symbols; never reads wallpaper or screen.
final class HubDevicePreview: NSView {
    enum Tone { case online, offline, neutral }

    static let size = NSSize(width: 560, height: 236)

    var tone: Tone = .neutral { didSet { updateColors() } }

    private let gradient = CAGradientLayer()
    private let glow = CAGradientLayer()
    private let symbolView = NSImageView()
    private let nameLabel = HubTheme.makeLabel("", size: 20, weight: .semibold, color: .white)
    private let detailLabel = HubTheme.makeLabel("", size: 12.5, weight: .medium, color: NSColor.white.withAlphaComponent(0.82))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 18
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        glow.type = .radial
        glow.startPoint = CGPoint(x: 0.78, y: 0.85)
        glow.endPoint = CGPoint(x: 1.35, y: -0.2)
        layer?.addSublayer(gradient)
        layer?.addSublayer(glow)
        pinSize(width: Self.size.width, height: Self.size.height)

        symbolView.translatesAutoresizingMaskIntoConstraints = false
        symbolView.imageScaling = .scaleProportionallyUpOrDown
        symbolView.contentTintColor = .white
        symbolView.setAccessibilityElement(false)
        nameLabel.alignment = .center
        detailLabel.alignment = .center
        let stack = HubTheme.makeStack([symbolView, nameLabel, detailLabel], orientation: .vertical, alignment: .centerX, spacing: 6)
        stack.setCustomSpacing(14, after: symbolView)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            nameLabel.widthAnchor.constraint(lessThanOrEqualToConstant: Self.size.width - 48),
            detailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: Self.size.width - 48)
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        updateColors()
    }

    required convenience init?(coder: NSCoder) { fatalError() }

    func configure(symbol: String, name: String, detail: String, tone: Tone) {
        symbolView.image = HubTheme.symbolImage(symbol, size: 64, weight: .light)
        nameLabel.stringValue = name
        detailLabel.stringValue = detail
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
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let dark = HubTheme.isDark(effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let start: NSColor, end: NSColor
            switch tone {
            case .online:
                start = .controlAccentColor
                end = NSColor.controlAccentColor.blended(withFraction: 0.55, of: .systemTeal) ?? .systemTeal
            case .offline:
                start = .systemGray
                end = NSColor.systemGray.blended(withFraction: 0.35, of: .black) ?? .darkGray
            case .neutral:
                start = .systemIndigo
                end = .controlAccentColor
            }
            let shade: CGFloat = dark ? 0.28 : 0
            let colors = [start, end].map { ($0.blended(withFraction: shade, of: .black) ?? $0).cgColor }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            gradient.colors = colors
            glow.colors = [NSColor.white.withAlphaComponent(dark ? 0.16 : 0.24).cgColor, NSColor.white.withAlphaComponent(0).cgColor]
            CATransaction.commit()
        }
    }
}

/// Large quick-action tile below the preview: icon over title, hover / pressed / disabled states.
final class HubActionTile: HubActionControl {
    static let size = NSSize(width: 128, height: 76)

    private let icon = NSImageView()
    private let titleLabel = HubTheme.makeLabel("", size: 12, weight: .medium)
    private(set) var isPrimary = false
    private var pressed = false {
        didSet { if pressed != oldValue { refreshAppearance() } }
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
            let fg: NSColor
            if tile.isPrimary {
                let alpha: CGFloat = !enabled ? 0.45 : (tile.pressed ? 0.78 : (active ? 0.9 : 1))
                layer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(alpha).cgColor
                layer.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
                layer.shadowColor = NSColor.controlAccentColor.withAlphaComponent(enabled ? 0.28 : 0).cgColor
                fg = .white
            } else {
                let overlay: CGFloat = !enabled ? 0 : (tile.pressed ? 0.10 : (active ? 0.05 : 0))
                let base: NSColor = dark ? NSColor.white.withAlphaComponent(0.07) : .controlBackgroundColor
                let bg = dark
                    ? NSColor.white.withAlphaComponent(0.07 + overlay)
                    : (overlay > 0 ? (base.blended(withFraction: overlay, of: .labelColor) ?? base) : base)
                layer.backgroundColor = bg.cgColor
                layer.borderColor = (dark ? NSColor.white.withAlphaComponent(active ? 0.2 : 0.12) : NSColor.labelColor.withAlphaComponent(active ? 0.15 : 0.09)).cgColor
                layer.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.25 : 0.05).cgColor
                fg = enabled ? .labelColor : .tertiaryLabelColor
            }
            layer.shadowRadius = 6
            layer.shadowOffset = CGSize(width: 0, height: -2)
            layer.shadowOpacity = 1
            tile.icon.contentTintColor = tile.isPrimary ? fg : (enabled ? .controlAccentColor : .tertiaryLabelColor)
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

/// Right-hand device overview: gradient preview + up to four real quick actions + optional note.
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
