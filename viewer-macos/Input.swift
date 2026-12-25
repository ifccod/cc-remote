import AppKit

private extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

enum RemoteAction: String, CaseIterable {
    case previousSpace = "上一个桌面"
    case nextSpace = "下一个桌面"
    case missionControl = "调度中心"
    case appWindows = "应用窗口"
    case showDesktop = "显示桌面"
    case inputSource = "切换中/英输入法"

    var keyCode: UInt16 {
        switch self {
        case .previousSpace: return 123
        case .nextSpace: return 124
        case .missionControl: return 126
        case .appWindows: return 125
        case .showDesktop: return 103 // F11，使用远端 macOS 的默认快捷键。
        case .inputSource: return 49 // Space, with Control on older Macs.
        }
    }
}

final class RemoteInput {
    static let languageKeyCode: UInt16 = 57
    var send: (Data, Bool) -> Void {
        get {
            { [weak self] data, hover in
                guard let self else { return }
                self.lastUse = ProcessInfo.processInfo.systemUptime
                if self.held == nil { self.wire(data, hover) } else if !hover, self.held!.count < 500 || data.first == 3 || data.first == 6 { self.held!.append(data) } // 排满后只留松开
            }
        }
        set { wire = newValue; held = nil }
    }
    private var held: [Data]?
    private var holdID = 0
    var holding: Bool { held != nil }
    /// 粘贴前等剪贴板传完：期间的按键和点击先排队，顺序不变。
    func hold() -> Int {
        held = []
        holdID += 1
        return holdID
    }
    /// 离开画面时不再等，排队的操作作废。返回是否真有作废的。
    /// 等待之前就按下的键，它的松开还要发，否则会一直按在主机上。
    func abandon() -> Bool {
        guard let queue = held else { return false }
        held = nil
        var pressed = Set<Data>()
        for data in queue where [2, 3, 5, 6].contains(data.first) {
            let mouse = data[0] < 4, id = mouse ? Data([data[2]]) : Data(data.dropFirst(4))
            if data[0] == 2 || data[0] == 5 { pressed.insert(id) } else if pressed.remove(id) == nil { wire(data, false) }
        }
        return true
    }
    /// 没传到就去掉排队的 ⌘V，免得贴出主机上的旧内容。
    @discardableResult
    func resume(_ id: Int, paste: Bool) -> Bool {
        guard id == holdID, let queue = held else { return false }
        held = nil
        let v = Data("KeyV".utf8)
        for data in queue where paste || !(data.first == 5 && data[1] & 8 != 0 && data.dropFirst(4) == v) { wire(data, false) }
        return true
    }
    func holding(_ id: Int) -> Bool { held != nil && id == holdID }

    /// 语音听写等直接送来的文字。Linux 主机还不收这种消息。
    var acceptsText = true
    func text(_ text: String) {
        guard acceptsText else { return }
        for (i, line) in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if i > 0 { newline() }
            var rest = line[...]
            while !rest.isEmpty {
                let part = rest.prefix(100)
                rest = rest.dropFirst(100)
                if let data = try? JSONSerialization.data(withJSONObject: ["type": "text", "text": String(part)]) { send(data, false) }
            }
        }
    }
    /// 发 ⇧回车：聊天软件里单独的回车会把说到一半的话发出去。终端里仍可能执行。
    private func newline() {
        let held = keys.contains(56) || keys.contains(60)
        if !held { key(56, down: true, mods: 1) }
        key(36, down: true, mods: 1)
        key(36, down: false, mods: 1)
        if !held { key(56, down: false, mods: 0) }
    }
    func tap(_ code: UInt16) {
        key(code, down: true, mods: 0)
        key(code, down: false, mods: 0)
    }
    private var wire: (Data, Bool) -> Void = { _, _ in }
    /// Capabilities advertised by the host. An empty set means an older host.
    var inputFeatures: Set<String> = []
    var macOSHost = false { didSet { languageKeyUsed = false } }
    private var lastLanguagePress: TimeInterval?
    private var languageKeyUsed = false
    private var keys = Set<UInt16>()
    private var buttons = Set<UInt8>()
    private(set) var lastUse = -Double.infinity
    /// 没按着任何键，而且几秒没有操作。
    var idle: Bool { keys.isEmpty && buttons.isEmpty && ProcessInfo.processInfo.systemUptime - lastUse > 3 }
    private var seq: UInt32 = 0
    private var x: UInt16 = 0, y: UInt16 = 0
    private var pinch: CGPoint?
    private var rotationPoint: CGPoint?
    private var activeScroll: (inertia: Bool, pixels: Bool, continuous: Bool)?
    private var lastSmartZoom: CGPoint?

    static func modifiers(_ flags: NSEvent.ModifierFlags) -> UInt8 {
        var bits: UInt8 = 0
        if flags.contains(.shift) { bits |= 1 }
        if flags.contains(.control) { bits |= 2 }
        if flags.contains(.option) { bits |= 4 }
        if flags.contains(.command) { bits |= 8 }
        if flags.contains(.capsLock) { bits |= 16 }
        return bits
    }

    @discardableResult
    func key(_ key: UInt16, down: Bool, mods: UInt8, repeated: Bool = false) -> Bool {
        guard Int(key) < macKeySlots.count, let code = macKeySlots[Int(key)].split(separator: "|").first else { return false }
        if down { keys.insert(key) } else if keys.remove(key) == nil { return true }
        var data = Data([down ? 5 : 6, mods, repeated ? 1 : 0, UInt8(code.utf8.count)])
        data.append(contentsOf: code.utf8)
        send(data, false)
        return true
    }

    func keyboard(_ event: NSEvent) -> Bool {
        let keyCode = event.keyCode
        var mods = Self.modifiers(event.modifierFlags)
        if macOSHost && keyCode == Self.languageKeyCode && !inputFeatures.contains("caps-lock") {
            // The Chinese 中/英 key can emit flagsChanged with the lock bit
            // clear. Its state describes the local lock, not a physical key-up.
            if event.type == .keyUp || (event.type == .keyDown && event.isARepeat) { return true }
            if let previous = lastLanguagePress, event.timestamp >= previous,
               event.timestamp - previous < 0.15 { return true }
            lastLanguagePress = event.timestamp
            languageKeyUsed = true
            perform(.inputSource)
            return true
        }
        if languageKeyUsed && macOSHost { mods &= ~16 }
        if event.type == .flagsChanged {
            guard (54...63).contains(keyCode) else { return false }
            let flags: [NSEvent.ModifierFlags] = [.command, .command, .shift, .capsLock, .option, .control, .shift, .option, .control, .function]
            let down = event.modifierFlags.contains(flags[Int(keyCode) - 54]) && !keys.contains(keyCode)
            return key(keyCode, down: down, mods: mods)
        }
        return key(keyCode, down: event.type == .keyDown, mods: mods, repeated: event.isARepeat)
    }

    func pointer(_ point: CGPoint, mods: UInt8, button: UInt8? = nil, down: Bool = false) {
        updatePointer(point)
        var data = Data([button == nil ? 1 : down ? 2 : 3, mods])
        if let button {
            if down { buttons.insert(button) } else if buttons.remove(button) == nil { return }
            data.append(button)
        }
        seq &+= 1
        data.put(x)
        data.put(y)
        data.put(seq)
        send(data, button == nil && buttons.isEmpty)
    }

    /// Updates the coordinate carried by subsequent wheel frames without
    /// emitting a redundant mouse-move packet.
    func updatePointer(_ point: CGPoint) {
        x = UInt16((min(1, max(0, point.x)) * 65535).rounded())
        y = UInt16((min(1, max(0, point.y)) * 65535).rounded())
    }

    private func gestureFrame(tag: UInt8, phase: UInt8, at point: CGPoint, value: CGFloat) -> Data {
        updatePointer(point)
        var data = Data([tag, phase])
        data.put(x)
        data.put(y)
        data.put(Float(value).bitPattern)
        return data
    }

    private func gesturePhase(_ phase: String) -> UInt8 {
        switch phase {
        case "begin": return 1
        case "change": return 2
        case "end": return 4
        default: return 8
        }
    }

    func scroll(dx: Float, dy: Float, pixels: Bool, mods: UInt8,
                phase: UInt8 = 0, momentum: UInt8 = 0, continuous: Bool = false) {
        var data: Data
        let flags: UInt8 = pixels ? 3 : 2
        if inputFeatures.contains("wheel-phase") {
            if momentum == 1 || phase == 1 || phase == 128 {
                activeScroll = (momentum == 1, pixels, continuous)
            } else if phase == 4 || phase == 8 || momentum == 3 {
                activeScroll = nil
            }
            let wheelFlags: UInt8 = continuous ? flags | 4 : flags
            data = Data([7, mods, wheelFlags, phase, momentum])
        } else {
            data = Data([4, mods, flags])
        }
        data.put(x)
        data.put(y)
        data.put((-dx).bitPattern)
        data.put((-dy).bitPattern)
        // Only replaceable changed frames use the unordered mouse channel.
        // Boundary frames stay reliable so a lost ended/cancelled event cannot
        // leave the host in a pressed or rubber-band state.
        let boundary = phase == 128 || phase == 1 || phase == 4 || phase == 8
            || momentum == 1 || momentum == 3
        send(data, !boundary)
    }

    private func sendMagnify(_ phase: String, at point: CGPoint, amount: CGFloat = 0) {
        if inputFeatures.contains("gesture-binary") {
            send(gestureFrame(tag: 8, phase: gesturePhase(phase), at: point, value: amount), phase == "change")
            return
        }
        let message: [String: Any] = ["type": "magnify", "phase": phase, "amount": amount, "x": point.x, "y": point.y]
        if let data = try? JSONSerialization.data(withJSONObject: message) { send(data, false) }
    }

    private func sendRotate(_ phase: String, at point: CGPoint, rotation: CGFloat = 0) {
        if inputFeatures.contains("gesture-binary") {
            send(gestureFrame(tag: 9, phase: gesturePhase(phase), at: point, value: rotation), phase == "change")
            return
        }
        let message: [String: Any] = ["type": "rotate", "phase": phase, "rotation": rotation,
                                      "x": point.x, "y": point.y]
        if let data = try? JSONSerialization.data(withJSONObject: message) { send(data, false) }
    }

    private func sendSmartZoom(at point: CGPoint, restore: Bool) {
        let message: [String: Any] = ["type": "smartZoom", "restore": restore,
                                      "x": point.x, "y": point.y]
        if let data = try? JSONSerialization.data(withJSONObject: message) { send(data, false) }
    }

    func magnify(at point: CGPoint, amount: CGFloat, phase: NSEvent.Phase) {
        lastSmartZoom = nil
        if phase.contains(.cancelled) { endMagnify(); return }
        guard point.x.isFinite, point.y.isFinite, amount.isFinite else { endMagnify(); return }
        if phase.contains(.began) || (phase.isEmpty && pinch == nil) {
            endMagnify()
            sendMagnify("begin", at: point)
        } else if pinch == nil { return }
        pinch = point
        if amount != 0 { sendMagnify("change", at: point, amount: amount) }
        if phase.contains(.ended) { endMagnify() }
    }

    func endMagnify() {
        guard let point = pinch else { return }
        pinch = nil
        sendMagnify("end", at: point)
    }

    // AppKit 双指轻点两下。通过已有缩放协议模拟放大与还原，兼容旧 Mac 主机。
    func smartZoom(at point: CGPoint) {
        guard pinch == nil, buttons.isEmpty, point.x.isFinite, point.y.isFinite else { return }
        let restore = lastSmartZoom.map { hypot($0.x - point.x, $0.y - point.y) < 0.04 } ?? false
        if inputFeatures.contains("smart-zoom") {
            sendSmartZoom(at: point, restore: restore)
        } else {
            sendMagnify("begin", at: point)
            sendMagnify("change", at: point, amount: restore ? -0.5 : 1)
            sendMagnify("end", at: point)
        }
        lastSmartZoom = restore ? nil : point
    }

    func rotate(at point: CGPoint, amount: CGFloat, phase: NSEvent.Phase) {
        guard inputFeatures.contains("rotate") else { return }
        guard !phase.contains(.cancelled), point.x.isFinite, point.y.isFinite, amount.isFinite else { endRotation(); return }
        if phase.contains(.began) || (phase.isEmpty && rotationPoint == nil && amount != 0) {
            endRotation()
            sendRotate("begin", at: point)
        } else if rotationPoint == nil { return }
        rotationPoint = point
        if phase.contains(.changed) || (phase.isEmpty && amount != 0) {
            sendRotate("change", at: point, rotation: amount)
        }
        if phase.contains(.ended) { endRotation() }
    }

    func endRotation() {
        guard let point = rotationPoint else { return }
        rotationPoint = nil
        sendRotate("end", at: point)
    }

    func perform(_ action: RemoteAction) {
        if action == .inputSource {
            guard macOSHost else { return }
            if inputFeatures.contains("input-source") {
                send(Data("switch-input-source".utf8), false)
                return
            }
            // Older hosts understand only ordinary keys. Never add a shortcut
            // to a user's active chord or release their held modifiers.
            guard keys.isEmpty else { return }
        }
        let code = action.keyCode
        let held = keys.contains(59) || keys.contains(62)
        let control = action != .showDesktop
        guard !keys.contains(code), control || !held else { return }
        let mods: UInt8 = control ? 2 : 0
        if control && !held { key(59, down: true, mods: 2) }
        key(code, down: true, mods: mods)
        key(code, down: false, mods: mods)
        if control && !held { key(59, down: false, mods: 0) }
    }

    func cancelGestures() {
        endMagnify()
        endRotation()
        lastSmartZoom = nil
    }

    func release() {
        lastLanguagePress = nil
        cancelGestures()
        if let scroll = activeScroll {
            activeScroll = nil
            if inputFeatures.contains("wheel-phase") {
                self.scroll(dx: 0, dy: 0, pixels: scroll.pixels, mods: 0,
                            phase: scroll.inertia ? 0 : 8, momentum: scroll.inertia ? 3 : 0,
                            continuous: scroll.continuous)
            }
        }
        for code in keys { key(code, down: false, mods: 0) }
        let point = CGPoint(x: CGFloat(x) / 65535, y: CGFloat(y) / 65535)
        for button in buttons { pointer(point, mods: 0, button: button) }
    }
}
