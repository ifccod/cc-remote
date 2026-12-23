import AppKit

/// 盖在远程窗口上的整页提示：连接进度、连不上的原因、断线重连。
/// 配色与主面板的设备卡片一致，固定深色，不随系统外观变化。
@MainActor final class StageView: NSView {
    enum Step: Int, CaseIterable {
        case finding, verifying, waiting
        var title: String { ["找到对方电脑", "核对身份", "等待画面"][rawValue] }
    }
    struct Button { let title: String; var primary = false; let run: () -> Void }

    static let paper = NSColor(srgbRed: 0.975, green: 0.972, blue: 0.956, alpha: 1)
    static let ink = NSColor(srgbRed: 0.095, green: 0.19, blue: 0.20, alpha: 1)
    static let jade = NSColor(srgbRed: 0.69, green: 0.86, blue: 0.81, alpha: 1)
    static let amber = NSColor(srgbRed: 1, green: 0.70, blue: 0.48, alpha: 1)

    private let gradient = CAGradientLayer()
    private let ring = NSView(), icon = NSImageView()
    private let title = NSTextField(wrappingLabelWithString: ""), detail = NSTextField(wrappingLabelWithString: "")
    private let steps = NSStackView(), tips = NSTextField(wrappingLabelWithString: "")
    let code = NSSecureTextField()
    private let buttons = NSStackView()
    private var actions = [StageButton]()
    private(set) var step: Step?
    /// 被整页盖住的表单。只盖不藏的话，回车和 Tab 仍会落到它的按钮和输入框上。
    weak var covered: NSView?
    var titleText: String { title.stringValue }
    var detailText: String { detail.stringValue }
    var buttonTitles: [String] { actions.map(\.title) }
    /// 按钮整体离窗口中线多远。
    var buttonOffset: CGFloat {
        let boxes = actions.map { $0.convert($0.bounds, to: self) }
        return abs(((boxes.map(\.minX).min() ?? 0) + (boxes.map(\.maxX).max() ?? 0)) / 2 - bounds.midX)
    }
    #if LOOPBACK_TEST
    func pressForTesting(_ title: String) { actions.first { $0.title == title }?.performClick(nil) }
    #endif

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)
        translatesAutoresizingMaskIntoConstraints = false
        gradient.type = .radial
        gradient.startPoint = CGPoint(x: 0.8, y: 1)
        gradient.endPoint = CGPoint(x: 0.1, y: 0.1)
        layer?.addSublayer(gradient)

        ring.wantsLayer = true
        ring.layer?.cornerRadius = 36
        ring.layer?.borderWidth = 1
        icon.setAccessibilityElement(false)
        icon.translatesAutoresizingMaskIntoConstraints = false
        ring.addSubview(icon)
        title.font = .systemFont(ofSize: 21, weight: .semibold)
        title.textColor = .white
        detail.font = .systemFont(ofSize: 13)
        detail.textColor = NSColor.white.withAlphaComponent(0.74)
        tips.font = .systemFont(ofSize: 13)
        tips.textColor = NSColor.white.withAlphaComponent(0.86)
        for label in [title, detail] { label.alignment = .center }
        for label in [title, detail, tips] { label.preferredMaxLayoutWidth = 400; label.isSelectable = false }
        steps.orientation = .vertical
        steps.alignment = .leading
        steps.spacing = 9
        code.placeholderString = "访问口令"
        code.setAccessibilityLabel("访问口令")
        code.alignment = .center
        code.controlSize = .large
        code.bezelStyle = .roundedBezel
        code.font = .systemFont(ofSize: 15)
        code.target = self
        code.action = #selector(submit)
        (code.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false // 只在按回车时提交
        buttons.spacing = 8
        for row in [buttons, steps] { row.setHuggingPriority(.required, for: .horizontal) } // 换页后按新内容收紧，才能居中

        let stack = NSStackView(views: [ring, title, detail, steps, tips, code, buttons])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 18
        stack.setCustomSpacing(16, after: ring)
        stack.setCustomSpacing(6, after: title)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            ring.widthAnchor.constraint(equalToConstant: 72), ring.heightAnchor.constraint(equalToConstant: 72),
            icon.centerXAnchor.constraint(equalTo: ring.centerXAnchor), icon.centerYAnchor.constraint(equalTo: ring.centerYAnchor),
            code.widthAnchor.constraint(equalToConstant: 220),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
        ])
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        CATransaction.commit()
    }
    // 盖住下面的画面和表单，点击和滚动都不透下去。
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    @objc private func submit() { actions.first(where: \.primary)?.performClick(nil) }

    private func show(_ symbol: String, warning: Bool, veil: Bool, title text: String, detail note: String, tips list: [String], asksCode: Bool, buttons items: [Button]) {
        let tint = warning ? Self.amber : Self.jade
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 28, weight: .light))
        icon.contentTintColor = tint
        ring.layer?.backgroundColor = tint.withAlphaComponent(0.11).cgColor
        ring.layer?.borderColor = tint.withAlphaComponent(0.34).cgColor
        let base = NSColor(srgbRed: 0.047, green: 0.071, blue: 0.075, alpha: 1)
        gradient.colors = veil ? [base.withAlphaComponent(0.74).cgColor, base.withAlphaComponent(0.74).cgColor]
            : [NSColor(srgbRed: 0.17, green: 0.36, blue: 0.35, alpha: 1).cgColor, NSColor(srgbRed: 0.082, green: 0.098, blue: 0.102, alpha: 1).cgColor]
        title.stringValue = text
        detail.stringValue = note
        detail.isHidden = note.isEmpty
        tips.stringValue = list.map { "•  " + $0 }.joined(separator: "\n")
        tips.isHidden = list.isEmpty
        code.isHidden = !asksCode
        code.stringValue = ""
        steps.isHidden = true
        step = nil
        actions.forEach { $0.removeFromSuperview() }
        actions = items.map { StageButton($0) }
        actions.forEach { buttons.addArrangedSubview($0) }
        actions.first(where: \.primary)?.keyEquivalent = "\r"
        if !veil { covered?.isHidden = true }
        let appeared = isHidden
        isHidden = false
        if appeared || warning { NSAccessibility.post(element: self, notification: .layoutChanged, userInfo: [.uiElements: [title]]) }
        if asksCode { window?.makeFirstResponder(code) }
    }

    func progress(_ next: Step, name: String, cancel: @escaping () -> Void) {
        let text = "正在连接 \(name)"
        if isHidden || step == nil || title.stringValue != text {
            show("display", warning: false, veil: false, title: text, detail: "第一次连接可能要几秒", tips: [], asksCode: false, buttons: [Button(title: "取消", run: cancel)])
        }
        guard step != next else { return }
        step = next
        steps.isHidden = false
        steps.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for s in Step.allCases {
            let mark: NSView
            if s == next {
                let spinner = NSProgressIndicator()
                spinner.style = .spinning
                spinner.controlSize = .small
                spinner.startAnimation(nil)
                mark = spinner
            } else {
                let done = s.rawValue < next.rawValue
                let image = NSImageView(image: NSImage(systemSymbolName: done ? "checkmark.circle.fill" : "circle", accessibilityDescription: done ? "已完成" : "未开始")!)
                image.contentTintColor = done ? Self.jade : NSColor.white.withAlphaComponent(0.35)
                mark = image
            }
            mark.widthAnchor.constraint(equalToConstant: 18).isActive = true
            let label = NSTextField(labelWithString: s.title)
            label.textColor = NSColor.white.withAlphaComponent(s.rawValue > next.rawValue ? 0.5 : 1)
            let row = NSStackView(views: [mark, label])
            row.spacing = 10
            steps.addArrangedSubview(row)
        }
        NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [.announcement: next.title, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    func searching(cancel: @escaping () -> Void) {
        show("magnifyingglass", warning: false, veil: false, title: "正在查找附近的电脑", detail: "找到后请核对设备名称", tips: [], asksCode: false, buttons: [Button(title: "取消", run: cancel)])
    }
    func failed(name: String, message: String, tips: [String], asksCode: Bool, buttons: [Button]) {
        show(asksCode ? "lock" : "exclamationmark.triangle", warning: true, veil: false, title: asksCode ? "\(name) 需要访问口令" : "连不上 \(name)",
             detail: message, tips: tips, asksCode: asksCode, buttons: buttons)
    }
    /// 画面留在下面，压暗后提示。
    func lost(attempt: Int, retry: @escaping () -> Void, leave: @escaping () -> Void) {
        show("arrow.clockwise", warning: false, veil: true, title: "连接中断，正在重连", detail: "第 \(attempt) 次尝试 · 恢复后会回到刚才的画面", tips: [], asksCode: false,
             buttons: [Button(title: "立即重试", primary: true, run: retry), Button(title: "断开", run: leave)])
    }
}

@MainActor final class StageButton: NSButton {
    let primary: Bool
    private let run: () -> Void
    init(_ item: StageView.Button) {
        primary = item.primary
        run = item.run
        super.init(frame: .zero)
        title = item.title
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        target = self
        action = #selector(press)
        attributedTitle = NSAttributedString(string: item.title, attributes: [
            .foregroundColor: primary ? StageView.ink : .white, .font: NSFont.systemFont(ofSize: 13, weight: primary ? .semibold : .medium)])
        heightAnchor.constraint(equalToConstant: 36).isActive = true
        widthAnchor.constraint(equalToConstant: ceil(attributedTitle.size().width) + 38).isActive = true
        paint()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isHighlighted: Bool { didSet { paint() } }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill() }
    private func paint() {
        let strong = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        layer?.backgroundColor = (primary ? StageView.paper.withAlphaComponent(isHighlighted ? 0.8 : 1) : NSColor.white.withAlphaComponent(isHighlighted ? 0.2 : 0.09)).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(primary ? 0 : strong ? 0.7 : 0.25).cgColor
    }
    @objc private func press() { run() }
}

/// 首次连上后在右下角提示一次配对。
@MainActor final class PairTip: NSVisualEffectView {
    init(pair: @escaping () -> Void, later: @escaping () -> Void) {
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: "下次不想再输口令？")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        let note = NSTextField(wrappingLabelWithString: "让主机记住这台 Mac，以后点一下就能连。要到主机上点「允许」。")
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 250
        let row = NSStackView(views: [StageButton(.init(title: "记住这台 Mac", primary: true, run: pair)), StageButton(.init(title: "以后再说", run: later))])
        let stack = NSStackView(views: [title, note, row])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 13), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -13)])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func mouseDown(with event: NSEvent) {}
}
