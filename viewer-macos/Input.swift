import AppKit

private extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

final class RemoteInput {
    var send: (Data, Bool) -> Void = { _, _ in }
    private var keys = Set<UInt16>()
    private var buttons = Set<UInt8>()
    private var seq: UInt32 = 0
    private var x: UInt16 = 0, y: UInt16 = 0
    private var pinch: CGPoint?
    private var swipeStart = [AnyHashable: CGPoint]()
    private var swiped = false
    private var lastSwipe = -TimeInterval.infinity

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
        let keyCode = event.keyCode, mods = Self.modifiers(event.modifierFlags)
        if event.type == .flagsChanged {
            guard (54...63).contains(keyCode) else { return false }
            let flags: [NSEvent.ModifierFlags] = [.command, .command, .shift, .capsLock, .option, .control, .shift, .option, .control, .function]
            let down = event.modifierFlags.contains(flags[Int(keyCode) - 54]) && !keys.contains(keyCode)
            return key(keyCode, down: down, mods: mods)
        }
        return key(keyCode, down: event.type == .keyDown, mods: mods, repeated: event.isARepeat)
    }

    func pointer(_ point: CGPoint, mods: UInt8, button: UInt8? = nil, down: Bool = false) {
        x = UInt16((min(1, max(0, point.x)) * 65535).rounded())
        y = UInt16((min(1, max(0, point.y)) * 65535).rounded())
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

    func scroll(dx: Float, dy: Float, pixels: Bool, mods: UInt8) {
        var data = Data([4, mods, pixels ? 3 : 2])
        data.put(x)
        data.put(y)
        data.put((-dx).bitPattern)
        data.put((-dy).bitPattern)
        send(data, false)
    }

    private func sendMagnify(_ phase: String, at point: CGPoint, amount: CGFloat = 0) {
        let message: [String: Any] = ["type": "magnify", "phase": phase, "amount": amount, "x": point.x, "y": point.y]
        if let data = try? JSONSerialization.data(withJSONObject: message) { send(data, false) }
    }

    func magnify(at point: CGPoint, amount: CGFloat, phase: NSEvent.Phase) {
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

    // 有些触控板只交付间接触点。要求每根手指沿同一主轴移动，排除捏合和两指滚动。
    func beginTouches(_ points: [AnyHashable: CGPoint]) {
        swipeStart = points
    }

    func moveTouches(_ points: [AnyHashable: CGPoint], at time: TimeInterval) {
        guard !swiped, (3...4).contains(points.count), points.count == swipeStart.count else { return }
        var arrow: UInt16?
        for (id, point) in points {
            guard let start = swipeStart[id] else { return }
            let dx = point.x - start.x, dy = point.y - start.y
            guard max(abs(dx), abs(dy)) >= 0.06, let direction = Self.arrow(dx, dy),
                  arrow == nil || arrow == direction else { return }
            arrow = direction
        }
        if let arrow { sendSwipe(arrow, at: time) }
    }

    func endTouches(at time: TimeInterval? = nil) {
        // 长轻扫抬手后，AppKit 仍可能补发同一次 swipe。
        if swiped, let time { lastSwipe = time }
        swipeStart.removeAll()
        swiped = false
    }

    private static func arrow(_ dx: CGFloat, _ dy: CGFloat) -> UInt16? {
        if abs(dx) > abs(dy) * 1.5 { return dx < 0 ? 123 : 124 }
        if abs(dy) > abs(dx) * 1.5 { return dy < 0 ? 125 : 126 }
        return nil
    }

    func swipe(deltaX: CGFloat, deltaY: CGFloat, at time: TimeInterval) {
        // AppKit 的 swipe 向左为正，NSTouch 的横坐标向右为正。
        guard !swiped, time - lastSwipe > 0.35, let arrow = Self.arrow(-deltaX, deltaY) else { return }
        sendSwipe(arrow, at: time)
    }

    private func sendSwipe(_ arrow: UInt16, at time: TimeInterval) {
        guard pinch == nil, !keys.contains(arrow) else { return }
        swiped = !swipeStart.isEmpty
        lastSwipe = time
        let held = keys.contains(59) || keys.contains(62)
        if !held { key(59, down: true, mods: 2) }
        key(arrow, down: true, mods: 2)
        key(arrow, down: false, mods: 2)
        if !held { key(59, down: false, mods: 0) }
    }

    func release() {
        endMagnify()
        endTouches()
        for code in keys { key(code, down: false, mods: 0) }
        let point = CGPoint(x: CGFloat(x) / 65535, y: CGFloat(y) / 65535)
        for button in buttons { pointer(point, mods: 0, button: button) }
    }
}
