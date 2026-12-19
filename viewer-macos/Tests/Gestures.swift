import AppKit

// 使用离屏窗口和合成鼠标事件。只记录发往数据通道的帧，不向系统派发输入。
@MainActor private final class TestApplication: NSApplication {
    override var isActive: Bool { true }
}
@MainActor private final class TestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var mouseLocationOutsideOfEventStream: NSPoint { CGPoint(x: 80, y: 80) }
}

@main struct Gestures {
    @MainActor static func main() throws {
        _ = TestApplication.shared
        let desktop = Desktop(frame: .zero)
        let input = desktop.input
        input.inputFeatures = ["wheel-phase", "rotate", "smart-zoom"]
        var frames = [Data]()
        var observedScrollHover = false
        var observedScrollBoundaryReliable = false
        input.send = { data, hover in
            if data.first == 7 {
                if data[3] == 2 { observedScrollHover = hover }
                if data[3] == 1 { observedScrollBoundaryReliable = !hover }
            }
            precondition(!hover || data.first == 4 || data.first == 7)
            frames.append(data)
        }
        let point = CGPoint(x: 0.25, y: 0.75)
        func checkPinch(_ amounts: [Double]) throws {
            let phases = ["begin"] + amounts.map { _ in "change" } + ["end"]
            let values = [0] + amounts + [0]
            precondition(frames.count == phases.count)
            for (i, data) in frames.enumerated() {
                let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                precondition(json["type"] as? String == "magnify" && json["phase"] as? String == phases[i])
                precondition(json["x"] as? Double == 0.25 && json["y"] as? Double == 0.75)
                precondition(json["amount"] as? Double == values[i])
            }
            frames.removeAll()
        }
        input.magnify(at: point, amount: 0.125, phase: .began)
        input.magnify(at: point, amount: -0.25, phase: .changed)
        input.magnify(at: point, amount: 0, phase: .ended)
        input.endMagnify()
        try checkPinch([0.125, -0.25])
        for finish in [{ input.magnify(at: point, amount: 0, phase: .cancelled) },
                       { desktop.releaseControl() }, { desktop.releaseControl(pause: true) }, { desktop.stop() }] {
            input.magnify(at: point, amount: 0, phase: .began)
            finish()
            input.magnify(at: point, amount: 0.5, phase: .changed)
            input.release()
            try checkPinch([])
        }

        func touches(_ count: Int, _ dx: CGFloat = 0, _ dy: CGFloat = 0) -> [AnyHashable: CGPoint] {
            var result = [AnyHashable: CGPoint]()
            for id in 0..<count { result[id] = CGPoint(x: 0.2 + CGFloat(id) / 10 + dx, y: 0.5 + dy) }
            return result
        }
        func checkKeys(_ arrow: String) {
            let codes = ["ControlLeft", arrow, arrow, "ControlLeft"]
            precondition(frames.count == 4)
            for (i, code) in codes.enumerated() {
                let prefix: [UInt8] = [i < 2 ? 5 : 6, i == 3 ? 0 : 2, 0, UInt8(code.utf8.count)]
                precondition(frames[i] == Data(prefix + code.utf8))
            }
            frames.removeAll()
        }
        var time = 1.0
        let cases: [(CGFloat, CGFloat, String)] = [(-1, 0, "ArrowRight"), (1, 0, "ArrowLeft"),
                                                   (0, 1, "ArrowUp"), (0, -1, "ArrowDown")]
        for (dx, dy, key) in cases {
            for count in [3, 4] {
                input.beginTouches(touches(count))
                input.moveTouches(touches(count, dx / 10, dy / 10), at: time)
                input.moveTouches(touches(count, dx / 5, dy / 5), at: time + 0.5)
                input.swipe(deltaX: -dx, deltaY: dy, at: time + 0.6)
                input.endTouches(at: time + 0.7)
                input.swipe(deltaX: -dx, deltaY: dy, at: time + 0.75)
                input.release()
                checkKeys(key)
                time += 1.5
            }
            input.swipe(deltaX: -dx, deltaY: dy, at: time)
            input.swipe(deltaX: -dx, deltaY: dy, at: time + 0.05)
            checkKeys(key)
            time += 1
        }
        for count in [2, 3, 5] {
            input.beginTouches(touches(count))
            input.moveTouches(touches(count, 0.01), at: time)
            input.moveTouches(touches(count, 0.1, 0.1), at: time)
            if count != 3 { input.moveTouches(touches(count, 0.1), at: time) }
            input.release()
            input.moveTouches(touches(count, 0.2), at: time)
        }
        precondition(frames.isEmpty)
        input.key(59, down: true, mods: 2)
        input.swipe(deltaX: 1, deltaY: 0, at: time)
        precondition(frames.count == 3)
        input.release()
        checkKeys("ArrowRight")
        for (action, key) in [(RemoteAction.previousSpace, "ArrowLeft"), (.nextSpace, "ArrowRight"),
                              (.missionControl, "ArrowUp"), (.appWindows, "ArrowDown")] {
            input.perform(action)
            checkKeys(key)
        }
        let f11 = [Data([5, 0, 0, 3] + "F11".utf8), Data([6, 0, 0, 3] + "F11".utf8)]
        input.perform(.showDesktop)
        precondition(frames == f11)
        frames.removeAll()
        let spread = touches(4).mapValues { CGPoint(x: $0.x < 0.35 ? $0.x - 0.1 : $0.x + 0.1, y: $0.y) }
        input.beginTouches(touches(4))
        input.moveTouches(spread, at: time + 1)
        input.moveTouches(spread, at: time + 2)
        input.endTouches()
        precondition(frames == f11)
        frames.removeAll()
        func checkSmartZoom(_ restore: Bool) {
            precondition(frames.count == 1)
            let json = try! JSONSerialization.jsonObject(with: frames[0]) as! [String: Any]
            precondition(json["type"] as? String == "smartZoom" && json["restore"] as? Bool == restore)
            frames.removeAll()
        }
        input.smartZoom(at: point)
        checkSmartZoom(false)
        input.smartZoom(at: point)
        checkSmartZoom(true)
        input.rotate(at: point, amount: 12, phase: .began)
        input.rotate(at: point, amount: 6, phase: .changed)
        input.rotate(at: point, amount: 0, phase: .ended)
        precondition(frames.count == 3 && (try! JSONSerialization.jsonObject(with: frames[1]) as! [String: Any])["type"] as? String == "rotate")
        frames.removeAll()
        input.beginTouches(touches(4))
        input.magnify(at: point, amount: 0, phase: .began)
        desktop.forwardGestures = false
        input.moveTouches(spread, at: time + 3)
        try checkPinch([])
        precondition(!desktop.requiresClick)
        desktop.autoCapture = false
        precondition(desktop.requiresClick)
        desktop.releaseControl(pause: true)
        desktop.autoCapture = true
        desktop.stop(keepPause: true)
        precondition(desktop.requiresClick)
        desktop.performRemoteAction(.showDesktop)
        desktop.stop()
        precondition(!desktop.requiresClick && frames.isEmpty)
        input.scroll(dx: 1, dy: 2, pixels: true, mods: 0, phase: 1, momentum: 2, continuous: true)
        precondition(frames.count == 1 && frames[0].first == 7 && frames[0][3] == 1 && frames[0][4] == 2 && observedScrollBoundaryReliable)
        frames.removeAll()
        input.scroll(dx: 0.5, dy: 0.75, pixels: true, mods: 0, phase: 2, momentum: 2, continuous: true)
        precondition(frames.count == 1 && frames[0].first == 7 && frames[0][3] == 2 && observedScrollHover)
        frames.removeAll()
        let legacyInput = RemoteInput()
        var legacyFrames = [Data]()
        legacyInput.send = { data, _ in legacyFrames.append(data) }
        legacyInput.scroll(dx: 1, dy: 2, pixels: true, mods: 0, phase: 1, momentum: 2, continuous: true)
        precondition(legacyFrames.count == 1 && legacyFrames[0].first == 4 && legacyFrames[0].count == 15)
        legacyInput.smartZoom(at: point)
        precondition(legacyFrames.count == 4)
        let legacyZoom = legacyFrames[1...3].compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        precondition(legacyZoom.map { $0["type"] as? String } == ["magnify", "magnify", "magnify"])
        legacyInput.rotate(at: point, amount: 12, phase: .changed)
        precondition(legacyFrames.count == 4)
        let binaryInput = RemoteInput()
        binaryInput.inputFeatures = ["gesture-binary", "rotate"]
        var binaryFrames = [Data]()
        binaryInput.send = { data, hover in
            binaryFrames.append(data)
            if data.first == 8 || data.first == 9 { precondition(hover == (data[1] == 2)) }
        }
        binaryInput.magnify(at: point, amount: 0.25, phase: .began)
        binaryInput.magnify(at: point, amount: 0.5, phase: .changed)
        binaryInput.magnify(at: point, amount: 0, phase: .ended)
        binaryInput.rotate(at: point, amount: 12, phase: .began)
        binaryInput.rotate(at: point, amount: 6, phase: .changed)
        binaryInput.rotate(at: point, amount: 0, phase: .ended)
        if !(binaryFrames.map { $0.first } == [8, 8, 8, 8, 9, 9, 9] && binaryFrames.allSatisfy { $0.count == 10 }) {
            fatalError("binary gestures \(binaryFrames.map { ($0.first ?? 0, $0.count, $0[1]) })")
        }
        let rect = CGRect(x: 0, y: 0, width: 320, height: 180)
        let window = TestWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = desktop
        var image: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, nil, &image) == 0)
        desktop.show(image!)
        desktop.layoutSubtreeIfNeeded()
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: CGPoint(x: 80, y: 80), modifierFlags: [], timestamp: 0,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        let down = event(.leftMouseDown), up = event(.leftMouseUp), move = event(.mouseMoved)
        func click() { desktop.mouseDown(with: down); desktop.mouseUp(with: up) }
        desktop.autoCapture = false
        desktop.start()
        desktop.mouseEntered(with: down)
        desktop.mouseMoved(with: move)
        precondition(desktop.requiresClick && frames.isEmpty)
        click()
        precondition(!desktop.requiresClick && frames.isEmpty)
        click()
        precondition(frames.map { $0[0] } == [2, 3])
        desktop.mouseDown(with: down)
        desktop.mouseExited(with: down)
        desktop.mouseUp(with: up)
        precondition(desktop.requiresClick && frames.map { $0[0] } == [2, 3, 2, 3])
        frames.removeAll()
        desktop.releaseControl(pause: true)
        desktop.autoCapture = true
        desktop.mouseMoved(with: move)
        desktop.performRemoteAction(.showDesktop)
        precondition(desktop.requiresClick && frames == f11)
        frames.removeAll()
        click()
        precondition(frames.isEmpty && !desktop.requiresClick)
        desktop.mouseExited(with: down)
        desktop.mouseEntered(with: down)
        click()
        precondition(frames.map { $0[0] } == [2, 3])
        desktop.stop()
        print("手势模拟通过，含四指张开、双指双击、轻扫去重、桌面指令、首次点击接管及移出松键")
    }
}
