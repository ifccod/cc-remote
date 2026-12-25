import AppKit
import Carbon

enum BinaryInputFrame: Equatable {
    case mouseMove(modifiers: UInt8, x: UInt16, y: UInt16, seq: UInt32)
    case mouseButton(down: Bool, modifiers: UInt8, button: UInt8, x: UInt16, y: UInt16, seq: UInt32)
    case wheel(modifiers: UInt8, isPixel: Bool, hasCoords: Bool, x: UInt16, y: UInt16, dx: Float, dy: Float)
    case wheelExtended(modifiers: UInt8, isPixel: Bool, hasCoords: Bool, continuous: Bool,
                       phase: UInt8, momentum: UInt8, x: UInt16, y: UInt16, dx: Float, dy: Float)
    case magnify(phase: UInt8, x: UInt16, y: UInt16, amount: Float)
    case rotate(phase: UInt8, x: UInt16, y: UInt16, rotation: Float)
    case smartZoom(restore: Bool, x: UInt16, y: UInt16)
    case key(down: Bool, modifiers: UInt8, isRepeat: Bool, code: String)

    static func decode(_ data: Data) -> BinaryInputFrame? {
        guard !data.isEmpty else { return nil }
        return data.withUnsafeBytes { raw -> BinaryInputFrame? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let count = raw.count
            let tag = base[0]
            switch tag {
            case 0x01:
                guard count == 10 else { return nil }
                let mods = base[1]
                let x = UInt16(base[2]) | (UInt16(base[3]) << 8)
                let y = UInt16(base[4]) | (UInt16(base[5]) << 8)
                let seq = UInt32(base[6])
                    | (UInt32(base[7]) << 8)
                    | (UInt32(base[8]) << 16)
                    | (UInt32(base[9]) << 24)
                return .mouseMove(modifiers: mods, x: x, y: y, seq: seq)
            case 0x02, 0x03:
                guard count == 11 else { return nil }
                let mods = base[1]
                let button = base[2]
                let x = UInt16(base[3]) | (UInt16(base[4]) << 8)
                let y = UInt16(base[5]) | (UInt16(base[6]) << 8)
                let seq = UInt32(base[7])
                    | (UInt32(base[8]) << 8)
                    | (UInt32(base[9]) << 16)
                    | (UInt32(base[10]) << 24)
                return .mouseButton(down: tag == 0x02, modifiers: mods, button: button, x: x, y: y, seq: seq)
            case 0x04:
                guard count == 15 else { return nil }
                let mods = base[1]
                let flags = base[2]
                let x = UInt16(base[3]) | (UInt16(base[4]) << 8)
                let y = UInt16(base[5]) | (UInt16(base[6]) << 8)
                let dxBits = UInt32(base[7])
                    | (UInt32(base[8]) << 8)
                    | (UInt32(base[9]) << 16)
                    | (UInt32(base[10]) << 24)
                let dyBits = UInt32(base[11])
                    | (UInt32(base[12]) << 8)
                    | (UInt32(base[13]) << 16)
                    | (UInt32(base[14]) << 24)
                let dx = Float(bitPattern: dxBits)
                let dy = Float(bitPattern: dyBits)
                guard dx.isFinite, dy.isFinite else { return nil }
                return .wheel(
                    modifiers: mods,
                    isPixel: (flags & 1) != 0,
                    hasCoords: (flags & 2) != 0,
                    x: x,
                    y: y,
                    dx: dx,
                    dy: dy
                )
            case 0x05, 0x06:
                guard count >= 4 else { return nil }
                let mods = base[1]
                let isRepeat = base[2] != 0
                let codeLen = Int(base[3])
                guard codeLen > 0, count == 4 + codeLen else { return nil }
                let codeBuf = UnsafeBufferPointer(start: base.advanced(by: 4), count: codeLen)
                guard let code = String(bytes: codeBuf, encoding: .utf8) else { return nil }
                return .key(down: tag == 0x05, modifiers: mods, isRepeat: isRepeat, code: code)
            case 0x07:
                guard count == 17 else { return nil }
                let mods = base[1]
                let flags = base[2]
                let x = UInt16(base[5]) | (UInt16(base[6]) << 8)
                let y = UInt16(base[7]) | (UInt16(base[8]) << 8)
                let dxBits = UInt32(base[9]) | (UInt32(base[10]) << 8) | (UInt32(base[11]) << 16) | (UInt32(base[12]) << 24)
                let dyBits = UInt32(base[13]) | (UInt32(base[14]) << 8) | (UInt32(base[15]) << 16) | (UInt32(base[16]) << 24)
                let dx = Float(bitPattern: dxBits), dy = Float(bitPattern: dyBits)
                guard dx.isFinite, dy.isFinite else { return nil }
                return .wheelExtended(modifiers: mods, isPixel: (flags & 1) != 0, hasCoords: (flags & 2) != 0,
                                      continuous: (flags & 4) != 0, phase: base[3], momentum: base[4],
                                      x: x, y: y, dx: dx, dy: dy)
            case 0x08, 0x09:
                guard count == 10 else { return nil }
                let phase = base[1]
                let x = UInt16(base[2]) | (UInt16(base[3]) << 8)
                let y = UInt16(base[4]) | (UInt16(base[5]) << 8)
                let bits = UInt32(base[6]) | (UInt32(base[7]) << 8) | (UInt32(base[8]) << 16) | (UInt32(base[9]) << 24)
                let value = Float(bitPattern: bits)
                guard value.isFinite else { return nil }
                return tag == 0x08 ? .magnify(phase: phase, x: x, y: y, amount: value)
                                   : .rotate(phase: phase, x: x, y: y, rotation: value)
            case 0x0A:
                guard count == 6 else { return nil }
                let x = UInt16(base[2]) | (UInt16(base[3]) << 8)
                let y = UInt16(base[4]) | (UInt16(base[5]) << 8)
                return .smartZoom(restore: base[1] != 0, x: x, y: y)
            default:
                return nil
            }
        }
    }
}

final class PlatformInputSession: NSObject, @unchecked Sendable {
    private let sessionID = UUID().uuidString
    private var display: CGDirectDisplayID
    private var bounds: CGRect
    private var keysDown: [CGKeyCode] = []
    private var buttonsDown: [Int64] = []
    private var pinchLocation: CGPoint?
    private var rotateLocation: CGPoint?
    private var forwardedToDaemon = false
    private var lastPointerSeq: UInt32 = 0
    private var hasPointerSeq = false
    private var lastPointerLocation: CGPoint?
    private var lastClickButton: UInt8 = 0xFF
    private var lastClickTime: TimeInterval = 0
    private var lastClickPoint: CGPoint = .zero
    private var lastClickCount: Int64 = 1
    private var activeScroll: (inertia: Bool, location: CGPoint, units: CGScrollEventUnit, continuous: Bool?)?
    private var scrollRemainderX = 0.0
    private var scrollRemainderY = 0.0
    private var secureInputEnabled = false
    private var secureInputCheckedAt: TimeInterval = -.infinity
    private let boundsQueue: DispatchQueue?
    private let postEvent: (CGEvent) -> Void
    /// 在输入队列上回调：左键松开时带坐标，按键按下时为 nil。
    var onUserAction: ((CGPoint?) -> Void)?

    init(display: CGDirectDisplayID, inputQueue: DispatchQueue? = nil) {
        self.display = display
        self.boundsQueue = inputQueue
        bounds = CGDisplayBounds(display)
        postEvent = { $0.post(tap: .cghidEventTap) }
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(updateBounds),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    init(bounds: CGRect, postEvent: @escaping (CGEvent) -> Void) {
        self.display = kCGNullDirectDisplay
        self.boundsQueue = nil
        self.bounds = bounds
        self.postEvent = postEvent
        super.init()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func updateBounds(_ notification: Notification) {
        if let boundsQueue {
            boundsQueue.async { [weak self] in
                guard let self else { return }
                self.bounds = CGDisplayBounds(self.display)
            }
        } else {
            bounds = CGDisplayBounds(display)
        }
    }

    func setDisplay(_ newDisplay: CGDirectDisplayID) {
        guard newDisplay != display else { return }
        releaseHeld()
        display = newDisplay
        bounds = CGDisplayBounds(newDisplay)
    }

    func releaseHeld() {
        if let scroll = activeScroll {
            postWheel(at: scroll.location, units: scroll.units, flags: [], continuous: scroll.continuous,
                      phase: scroll.inertia ? 0 : 8, momentum: scroll.inertia ? 3 : 0, dx: 0, dy: 0)
        }
        scrollRemainderX = 0
        scrollRemainderY = 0
        if let pinchLocation {
            self.pinchLocation = nil
            postMagnify(at: pinchLocation, phase: 4, amount: 0)
        }
        if let rotateLocation {
            self.rotateLocation = nil
            postRotate(at: rotateLocation, phase: 4, rotation: 0)
        }
        for key in keysDown {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)
            if Self.modifierKeys.contains(key) { event?.type = .flagsChanged }
            event?.flags = []
            event?.post(tap: .cghidEventTap)
        }
        keysDown.removeAll()
        if !buttonsDown.isEmpty, let point = CGEvent(source: nil)?.location ?? lastPointerLocation {
            for buttonNumber in buttonsDown {
                let up: CGEventType = buttonNumber == 0 ? .leftMouseUp : buttonNumber == 1 ? .rightMouseUp : .otherMouseUp
                if let event = Self.makeMouseEvent(type: up, point: point, cgButtonNumber: buttonNumber) {
                    postEvent(event)
                }
            }
        }
        buttonsDown.removeAll()
        if forwardedToDaemon {
            forwardedToDaemon = false
            PrivilegedInputClient.shared.release(sessionID: sessionID)
        }
    }

    /// The session selects the display. Coordinates are normalized within its captured image.
    func handle(_ data: Data) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - secureInputCheckedAt >= 0.1 {
            secureInputEnabled = IsSecureEventInputEnabled()
            secureInputCheckedAt = now
        }
        if secureInputEnabled,
           PrivilegedInputClient.shared.forward(sessionID: sessionID, display: display, data: data) {
            forwardedToDaemon = true
            return
        }
        handleDirect(data)
    }

    func handleDirect(_ data: Data) {
        guard let first = data.first else { return }
        if first != 0x7B {
            guard let frame = BinaryInputFrame.decode(data) else { return }
            handleBinary(frame)
            return
        }
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        switch message["type"] as? String {
        case "pointer":
            guard let nx = message["x"] as? Double,
                  let ny = message["y"] as? Double,
                  let point = point(normalizedX: nx, normalizedY: ny),
                  let action = message["action"] as? String else { return }
            let buttons = message["buttons"] as? Int ?? 0
            let seq = (message["seq"] as? Int).flatMap { $0 > 0 ? UInt32(truncatingIfNeeded: $0) : nil } ?? 0
            if seq != 0 {
                if action == "move" && hasPointerSeq && Int32(bitPattern: seq &- lastPointerSeq) <= 0 { return }
                if !hasPointerSeq || Int32(bitPattern: seq &- lastPointerSeq) > 0 {
                    lastPointerSeq = seq
                    hasPointerSeq = true
                }
            }
            let previousLocation = lastPointerLocation
            let buttonNumber: Int64
            let type: CGEventType
            if action == "move" {
                if buttons & 1 != 0 { (buttonNumber, type) = (0, .leftMouseDragged) }
                else if buttons & 2 != 0 { (buttonNumber, type) = (1, .rightMouseDragged) }
                else if buttons & 4 != 0 { (buttonNumber, type) = (2, .otherMouseDragged) }
                else if buttons & 8 != 0 { (buttonNumber, type) = (3, .otherMouseDragged) }
                else if buttons & 16 != 0 { (buttonNumber, type) = (4, .otherMouseDragged) }
                else { (buttonNumber, type) = (0, .mouseMoved) }
            } else {
                guard action == "down" || action == "up",
                      let domButton = message["button"] as? Int,
                      let mapped = Self.cgButtonNumber(for: domButton) else { return }
                let down = action == "down"
                buttonNumber = mapped
                type = mapped == 0 ? (down ? .leftMouseDown : .leftMouseUp)
                     : mapped == 1 ? (down ? .rightMouseDown : .rightMouseUp)
                     : (down ? .otherMouseDown : .otherMouseUp)
            }
            let eventPoint: CGPoint
            let deltaX: Int64
            let deltaY: Int64
            if type == .mouseMoved {
                let resolved = Self.resolvePointerMove(
                    point: point,
                    normalizedX: nx,
                    normalizedY: ny,
                    previous: previousLocation,
                    bounds: bounds
                )
                eventPoint = resolved.point
                deltaX = resolved.deltaX
                deltaY = resolved.deltaY
            } else {
                eventPoint = point
                deltaX = 0
                deltaY = 0
            }
            lastPointerLocation = eventPoint
            guard let event = Self.makeMouseEvent(
                type: type,
                point: eventPoint,
                cgButtonNumber: buttonNumber,
                deltaX: deltaX,
                deltaY: deltaY
            ) else { return }
            if action != "move" {
                if action == "down" {
                    if !buttonsDown.contains(buttonNumber) { buttonsDown.append(buttonNumber) }
                } else {
                    buttonsDown.removeAll { $0 == buttonNumber }
                }
                event.setIntegerValueField(.mouseEventClickState, value: Int64(message["clickCount"] as? Int ?? 1))
            }
            event.flags = flags(from: message)
            postEvent(event)
            if type == .leftMouseUp { onUserAction?(eventPoint) }

        case "magnify":
            guard let point = point(from: message),
                  let phase = Self.gesturePhase(from: message["phase"] as? String) else { return }
            let amount = (message["amount"] as? Double) ?? (phase == 2 ? .nan : 0.0)
            guard amount.isFinite else { return }
            handleMagnify(at: point, phase: phase, amount: amount)

        case "rotate":
            guard let point = point(from: message),
                  let phase = Self.gesturePhase(from: message["phase"] as? String) else { return }
            let rotation = (message["rotation"] as? Double) ?? (phase == 2 ? .nan : 0.0)
            guard rotation.isFinite else { return }
            handleRotate(at: point, phase: phase, rotation: rotation)

        case "smartZoom":
            guard let point = point(from: message), let restore = message["restore"] as? Bool else { return }
            postSmartZoom(at: point, restore: restore)

        case "wheel":
            guard let point = point(from: message),
                  let dx = message["dx"] as? Double, let dy = message["dy"] as? Double,
                  dx.isFinite, dy.isFinite else { return }
            postWheel(at: point, units: .pixel, flags: flags(from: message), continuous: message["continuous"] as? Bool,
                      phase: message["phase"] as? Int ?? 0, momentum: message["momentumPhase"] as? Int ?? 0,
                      dx: dx, dy: dy)

        case "key":
            guard let code = message["code"] as? String,
                  let action = message["action"] as? String, action == "down" || action == "up" else { return }
            postKey(
                code: code,
                down: action == "down",
                modifiers: message["modifiers"] as? Int ?? 0,
                isRepeat: message["repeat"] as? Bool == true
            )

        case "text":
            guard let text = message["text"] as? String else { return }
            for units in Self.textChunks(text) {
                for down in [true, false] {
                    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { return }
                    event.flags = []
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    event.post(tap: .cghidEventTap)
                }
            }
        default:
            return
        }
    }

    private func postWheel(at location: CGPoint?, units: CGScrollEventUnit, flags: CGEventFlags,
                           continuous: Bool?, phase: Int, momentum: Int, dx: Double, dy: Double,
                           updatePointer: Bool = false) {
        // 变化帧走无序通道，可能落在结束帧之后。无阶段的普通滚轮不依赖手势状态。
        let begins = phase == 128 || phase == 1 || momentum == 1
        let ends = phase == 4 || phase == 8 || momentum == 3
        if begins {
            scrollRemainderX = 0
            scrollRemainderY = 0
        } else if phase != 0 || momentum != 0 {
            guard activeScroll?.inertia == (phase == 0) else { return }
        }
        let (wheelY, exactY) = wheelDelta(dy, remainder: &scrollRemainderY)
        let (wheelX, exactX) = wheelDelta(dx, remainder: &scrollRemainderX)
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 2,
                                  wheel1: wheelY, wheel2: wheelX, wheel3: 0) else { return }
        if let location = location ?? lastPointerLocation ?? CGEvent(source: nil)?.location {
            event.location = location
            if updatePointer { lastPointerLocation = location }
        }
        event.flags = flags
        event.setIntegerValueField(CGEventField(rawValue: 99)!, value: Int64(phase))
        event.setIntegerValueField(CGEventField(rawValue: 123)!, value: Int64(momentum))
        if let continuous { event.setIntegerValueField(CGEventField(rawValue: 88)!, value: continuous ? 1 : 0) }
        event.setDoubleValueField(CGEventField(rawValue: 93)!, value: exactY)
        event.setDoubleValueField(CGEventField(rawValue: 94)!, value: exactX)
        if begins {
            activeScroll = (momentum == 1, event.location, units, continuous)
        } else if ends {
            activeScroll = nil
            scrollRemainderX = 0
            scrollRemainderY = 0
        } else if phase != 0 || momentum != 0 {
            activeScroll?.location = event.location
        }
        postEvent(event)
    }

    private func handleBinary(_ frame: BinaryInputFrame) {
        func postWheel(mods: UInt8, isPixel: Bool, hasCoords: Bool, continuous: Bool,
                       phase: UInt8, momentum: UInt8, xRaw: UInt16, yRaw: UInt16, dx: Float, dy: Float) {
            let location = hasCoords ? point(normalizedX: Double(xRaw) / 65535.0,
                                             normalizedY: Double(yRaw) / 65535.0) : nil
            guard !hasCoords || location != nil else { return }
            self.postWheel(at: location, units: isPixel ? .pixel : .line, flags: flags(fromBits: Int(mods)),
                           continuous: continuous, phase: Int(phase), momentum: Int(momentum),
                           dx: Double(dx), dy: Double(dy), updatePointer: hasCoords)
        }
        switch frame {
        case .mouseMove(let mods, let xRaw, let yRaw, let seq):
            if seq != 0 {
                if hasPointerSeq && Int32(bitPattern: seq &- lastPointerSeq) <= 0 { return }
                lastPointerSeq = seq
                hasPointerSeq = true
            }
            let nx = Double(xRaw) / 65535.0
            let ny = Double(yRaw) / 65535.0
            guard let point = point(normalizedX: nx, normalizedY: ny) else { return }
            let previousLocation = lastPointerLocation
            let buttonNumber: Int64
            let type: CGEventType
            if buttonsDown.contains(0) { (buttonNumber, type) = (0, .leftMouseDragged) }
            else if buttonsDown.contains(1) { (buttonNumber, type) = (1, .rightMouseDragged) }
            else if let other = buttonsDown.first(where: { $0 >= 2 }) { (buttonNumber, type) = (other, .otherMouseDragged) }
            else { (buttonNumber, type) = (0, .mouseMoved) }
            let eventPoint: CGPoint
            let deltaX: Int64
            let deltaY: Int64
            if type == .mouseMoved {
                let resolved = Self.resolvePointerMove(
                    point: point,
                    normalizedX: nx,
                    normalizedY: ny,
                    previous: previousLocation,
                    bounds: bounds
                )
                eventPoint = resolved.point
                deltaX = resolved.deltaX
                deltaY = resolved.deltaY
            } else {
                eventPoint = point
                deltaX = 0
                deltaY = 0
            }
            lastPointerLocation = eventPoint
            guard let event = Self.makeMouseEvent(
                type: type,
                point: eventPoint,
                cgButtonNumber: buttonNumber,
                deltaX: deltaX,
                deltaY: deltaY
            ) else { return }
            event.flags = flags(fromBits: Int(mods))
            postEvent(event)

        case .mouseButton(let down, let mods, let buttonCode, let xRaw, let yRaw, let seq):
            if seq != 0 {
                if !hasPointerSeq || Int32(bitPattern: seq &- lastPointerSeq) > 0 {
                    lastPointerSeq = seq
                    hasPointerSeq = true
                }
            }
            let nx = Double(xRaw) / 65535.0
            let ny = Double(yRaw) / 65535.0
            guard let point = point(normalizedX: nx, normalizedY: ny) else { return }
            lastPointerLocation = point
            guard let buttonNumber = Self.cgButtonNumber(for: Int(buttonCode)) else { return }
            let type: CGEventType = buttonNumber == 0 ? (down ? .leftMouseDown : .leftMouseUp)
                                  : buttonNumber == 1 ? (down ? .rightMouseDown : .rightMouseUp)
                                  : (down ? .otherMouseDown : .otherMouseUp)
            if down {
                let now = ProcessInfo.processInfo.systemUptime
                let adjacent = hypot(point.x - lastClickPoint.x, point.y - lastClickPoint.y) < 5.0
                if buttonCode == lastClickButton && (now - lastClickTime) < 0.48 && adjacent {
                    lastClickCount = min(3, lastClickCount + 1)
                } else {
                    lastClickCount = 1
                }
                lastClickButton = buttonCode
                lastClickTime = now
                lastClickPoint = point
                if !buttonsDown.contains(buttonNumber) { buttonsDown.append(buttonNumber) }
            } else {
                buttonsDown.removeAll { $0 == buttonNumber }
            }
            guard let event = Self.makeMouseEvent(type: type, point: point, cgButtonNumber: buttonNumber) else { return }
            event.setIntegerValueField(.mouseEventClickState, value: lastClickCount)
            event.flags = flags(fromBits: Int(mods))
            postEvent(event)
            if type == .leftMouseUp { onUserAction?(point) }

        case .wheel(let mods, let isPixel, let hasCoords, let xRaw, let yRaw, let dx, let dy):
            postWheel(mods: mods, isPixel: isPixel, hasCoords: hasCoords, continuous: false,
                      phase: 0, momentum: 0, xRaw: xRaw, yRaw: yRaw, dx: dx, dy: dy)

        case .wheelExtended(let mods, let isPixel, let hasCoords, let continuous, let phase, let momentum,
                            let xRaw, let yRaw, let dx, let dy):
            postWheel(mods: mods, isPixel: isPixel, hasCoords: hasCoords, continuous: continuous,
                      phase: phase, momentum: momentum, xRaw: xRaw, yRaw: yRaw, dx: dx, dy: dy)

        case .magnify(let phase, let xRaw, let yRaw, let amount):
            guard let point = point(normalizedX: Double(xRaw) / 65535.0,
                                    normalizedY: Double(yRaw) / 65535.0) else { return }
            handleMagnify(at: point, phase: phase, amount: Double(amount))

        case .rotate(let phase, let xRaw, let yRaw, let rotation):
            guard let point = point(normalizedX: Double(xRaw) / 65535.0,
                                    normalizedY: Double(yRaw) / 65535.0) else { return }
            handleRotate(at: point, phase: phase, rotation: Double(rotation))

        case .smartZoom(let restore, let xRaw, let yRaw):
            guard let point = point(normalizedX: Double(xRaw) / 65535.0,
                                    normalizedY: Double(yRaw) / 65535.0) else { return }
            postSmartZoom(at: point, restore: restore)

        case .key(let down, let mods, let isRepeat, let code):
            postKey(code: code, down: down, modifiers: Int(mods), isRepeat: isRepeat)
        }
    }

    private static func cgButtonNumber(for domButton: Int) -> Int64? {
        switch domButton {
        case 0: return 0
        case 1: return 2
        case 2: return 1
        case 3: return 3
        case 4: return 4
        default: return nil
        }
    }

    static func resolvePointerMove(
        point: CGPoint,
        normalizedX: Double,
        normalizedY: Double,
        previous: CGPoint?,
        bounds: CGRect
    ) -> (point: CGPoint, deltaX: Int64, deltaY: Int64) {
        var resolved = point
        let atLeft = !bounds.isEmpty && normalizedX <= 0
        let atRight = !bounds.isEmpty && !atLeft && normalizedX >= 1
        let atBottom = !bounds.isEmpty && normalizedY >= 1
        if atLeft {
            resolved.x = bounds.minX
        } else if atRight {
            resolved.x = bounds.maxX - 1
        }
        if atBottom {
            resolved.y = bounds.maxY - 1
        }
        var dx: Int64 = previous.map { Int64((resolved.x - $0.x).rounded()) } ?? 0
        var dy: Int64 = previous.map { Int64((resolved.y - $0.y).rounded()) } ?? 0
        if atLeft {
            dx = min(dx, -4)
        } else if atRight {
            dx = max(dx, 4)
        }
        if atBottom {
            dy = max(dy, 4)
        }
        return (resolved, dx, dy)
    }

    private static func makeMouseEvent(
        type: CGEventType,
        point: CGPoint,
        cgButtonNumber: Int64,
        deltaX: Int64 = 0,
        deltaY: Int64 = 0
    ) -> CGEvent? {
        let button: CGMouseButton = cgButtonNumber == 0 ? .left : cgButtonNumber == 1 ? .right : .center
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return nil }
        if cgButtonNumber >= 2 {
            event.setIntegerValueField(.mouseEventButtonNumber, value: cgButtonNumber)
        }
        if deltaX != 0 {
            event.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
        }
        if deltaY != 0 {
            event.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
        }
        return event
    }

    private func postKey(code: String, down: Bool, modifiers: Int, isRepeat: Bool) {
        guard let key = Self.keyCodes[code],
              let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { return }
        if down {
            if !keysDown.contains(key) { keysDown.append(key) }
        } else {
            keysDown.removeAll { $0 == key }
        }
        if Self.modifierKeys.contains(key) { event.type = .flagsChanged }
        var eventFlags = flags(fromBits: modifiers)
        if let classification = Self.keyClassificationFlags[key] {
            eventFlags.formUnion(classification)
        }
        if keysDown.contains(Self.fnKeyCode) {
            eventFlags.insert(.maskSecondaryFn)
        }
        event.flags = eventFlags
        if isRepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        postEvent(event)
        if down, !isRepeat { onUserAction?(nil) }
    }

    private static func gesturePhase(from raw: String?) -> UInt8? {
        switch raw {
        case "begin": return 1
        case "change": return 2
        case "end": return 4
        case "cancel", "cancelled": return 8
        default: return nil
        }
    }

    private func handleMagnify(at point: CGPoint, phase: UInt8, amount: Double) {
        switch phase {
        case 1:
            if let previous = pinchLocation {
                pinchLocation = nil
                postMagnify(at: previous, phase: 4, amount: 0)
            }
            pinchLocation = point
            postMagnify(at: point, phase: 1, amount: 0)
        case 2:
            guard pinchLocation != nil else { return }
            pinchLocation = point
            postMagnify(at: point, phase: 2, amount: amount)
        case 4, 8:
            guard pinchLocation != nil else { return }
            pinchLocation = nil
            postMagnify(at: point, phase: 4, amount: 0)
        default:
            return
        }
    }

    private func handleRotate(at point: CGPoint, phase: UInt8, rotation: Double) {
        switch phase {
        case 1:
            if let previous = rotateLocation {
                rotateLocation = nil
                postRotate(at: previous, phase: 4, rotation: 0)
            }
            rotateLocation = point
            postRotate(at: point, phase: 1, rotation: 0)
        case 2:
            guard rotateLocation != nil else { return }
            rotateLocation = point
            postRotate(at: point, phase: 2, rotation: rotation)
        case 4, 8:
            guard rotateLocation != nil else { return }
            rotateLocation = nil
            postRotate(at: point, phase: 4, rotation: 0)
        default:
            return
        }
    }

    private func postSmartZoom(at point: CGPoint, restore: Bool) {
        if let previous = pinchLocation {
            pinchLocation = nil
            postMagnify(at: previous, phase: 4, amount: 0)
        }
        postMagnify(at: point, phase: 1, amount: 0)
        postMagnify(at: point, phase: 2, amount: restore ? -0.5 : 1)
        postMagnify(at: point, phase: 4, amount: 0)
    }

    private func postMagnify(at point: CGPoint, phase: Int64, amount: Double) {
        // CoreGraphics gesture fields used by WebKit's macOS event tests.
        guard let event = CGEvent(source: nil) else { return }
        event.type = CGEventType(rawValue: 29)!
        event.location = point
        event.setIntegerValueField(CGEventField(rawValue: 110)!, value: 8)
        event.setIntegerValueField(CGEventField(rawValue: 132)!, value: phase)
        event.setDoubleValueField(CGEventField(rawValue: 113)!, value: amount)
        postEvent(event)
    }

    private func postRotate(at point: CGPoint, phase: Int64, rotation: Double) {
        guard let event = CGEvent(source: nil) else { return }
        event.type = CGEventType(rawValue: 29)!
        event.location = point
        event.setIntegerValueField(CGEventField(rawValue: 110)!, value: 5)
        event.setIntegerValueField(CGEventField(rawValue: 132)!, value: phase)
        event.setDoubleValueField(CGEventField(rawValue: 114)!, value: rotation)
        postEvent(event)
    }

    private func point(normalizedX x: Double, normalizedY y: Double) -> CGPoint? {
        // Quartz takes global points with a top-left origin, even on a Retina screen.
        guard !bounds.isEmpty else { return nil }
        return CGPoint(x: bounds.minX + min(max(x, 0), 1) * (bounds.width - 1),
                       y: bounds.minY + min(max(y, 0), 1) * (bounds.height - 1))
    }

    private func point(from message: [String: Any]) -> CGPoint? {
        guard let x = message["x"] as? Double, let y = message["y"] as? Double else { return nil }
        return point(normalizedX: x, normalizedY: y)
    }

    /// 几个字合成一个按键事件，每个最多 20 个 UTF-16 单位（系统上限），不拆开组合字符。
    /// 逐字发时事件太多，对方应用一卡，系统就会丢掉一部分。换行、制表等控制字符仍单独发。
    static func textChunks(_ text: String) -> [[UInt16]] {
        var chunks = [[UInt16]](), alone = true
        for character in text {
            let units = Array(character.utf16), control = units[0] < 0x20
            if alone || control || chunks[chunks.count - 1].count + units.count > 20 {
                chunks.append(units)
            } else {
                chunks[chunks.count - 1] += units
            }
            alone = control
        }
        return chunks
    }

    private func wheelDelta(_ webDelta: Double, remainder: inout Double) -> (value: Int32, exact: Double) {
        // DOM deltas increase down/right. Quartz wheel deltas increase up/left.
        // Keep the fractional part between packets so slow and inertial motion
        // does not disappear when each packet is converted to an integer.
        let exact = -webDelta + remainder
        let integral = exact.rounded(.towardZero)
        remainder = exact - integral
        return (
            Int32(min(max(integral, Double(Int32.min)), Double(Int32.max))),
            -webDelta
        )
    }

    private func flags(fromBits bits: Int) -> CGEventFlags {
        var flags: CGEventFlags = []
        if bits & 1 != 0 { flags.insert(.maskShift) }
        if bits & 2 != 0 { flags.insert(.maskControl) }
        if bits & 4 != 0 { flags.insert(.maskAlternate) }
        if bits & 8 != 0 { flags.insert(.maskCommand) }
        if bits & 16 != 0 { flags.insert(.maskAlphaShift) }
        return flags
    }

    private func flags(from message: [String: Any]) -> CGEventFlags {
        flags(fromBits: message["modifiers"] as? Int ?? 0)
    }

    private static let fnKeyCode: CGKeyCode = 0x3F
    private static let modifierKeys: ClosedRange<CGKeyCode> = 0x36...0x3F
    private static let nativeKeyClassificationFlags: CGEventFlags = [
        .maskNumericPad,
        .maskHelp,
        .maskSecondaryFn,
    ]
    private static let keyClassificationFlags: [CGKeyCode: CGEventFlags] = {
        let source = CGEventSource(stateID: .privateState)
        var map: [CGKeyCode: CGEventFlags] = [:]
        for key in keyCodes.values where !modifierKeys.contains(key) && map[key] == nil {
            if let flags = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true)?
                .flags.intersection(nativeKeyClassificationFlags),
               !flags.isEmpty {
                map[key] = flags
            }
        }
        return map
    }()

    private static let keyCodes: [String: CGKeyCode] = {
        var map: [String: CGKeyCode] = [:]
        map.reserveCapacity(120)
        for (i, slot) in macKeySlots.enumerated() where !slot.isEmpty {
            let code = CGKeyCode(i)
            for name in slot.split(separator: "|") {
                map[String(name)] = code
            }
        }
        return map
    }()
}
