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
                if data[3] == 8 || data[4] == 3 { precondition(!hover) }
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

        func checkKeys(_ arrow: String) {
            let codes = ["ControlLeft", arrow, arrow, "ControlLeft"]
            precondition(frames.count == 4)
            for (i, code) in codes.enumerated() {
                let prefix: [UInt8] = [i < 2 ? 5 : 6, i == 3 ? 0 : 2, 0, UInt8(code.utf8.count)]
                precondition(frames[i] == Data(prefix + code.utf8))
            }
            frames.removeAll()
        }
        input.key(59, down: true, mods: 2)
        input.perform(.nextSpace)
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

        // No events are posted to the desktop. A short 中/英 tap can arrive
        // with the lock bit clear or as a pair of closely spaced notifications.
        let localSource = CGEventSource(stateID: .privateState)!
        func language(_ ms: UInt64, _ lock: Bool, _ type: CGEventType = .flagsChanged) {
            let event = CGEvent(keyboardEventSource: localSource, virtualKey: 57, keyDown: type != .keyUp)!
            event.type = type
            event.flags = lock ? .maskAlphaShift : []
            event.timestamp = ms * 1_000_000
            precondition(input.keyboard(NSEvent(cgEvent: event)!))
        }
        input.macOSHost = true
        input.inputFeatures.insert("input-source")
        let sourceChange = Data("switch-input-source".utf8)
        language(1000, false)
        language(1030, true)
        precondition(frames == [sourceChange])
        language(1350, true)
        language(1700, false, .keyDown)
        language(1750, false, .keyUp)
        input.perform(.inputSource)
        input.release()
        precondition(frames == Array(repeating: sourceChange, count: 4))
        frames.removeAll()
        // The local lock light stays out of remote text after capture is released and resumed.
        let letter = CGEvent(keyboardEventSource: localSource, virtualKey: 0, keyDown: true)!
        letter.flags = .maskAlphaShift
        func type() { precondition(input.keyboard(NSEvent(cgEvent: letter)!)) }
        type()
        precondition(frames.first?[1] == 0)
        input.release()
        frames.removeAll()
        // A Mac without both input sources keeps the ordinary Caps Lock key.
        input.inputFeatures.remove("input-source")
        input.inputFeatures.insert("caps-lock")
        input.macOSHost = true
        language(1900, true)
        type()
        precondition(frames.count == 2 && frames[0] == Data([5, 16, 0, 8] + "CapsLock".utf8) && frames[1][1] == 16)
        input.release()
        input.inputFeatures.remove("caps-lock")
        frames.removeAll()
        language(2100, false)
        checkKeys("Space")
        input.macOSHost = false
        language(2500, true)
        language(2850, false)
        precondition(frames == [Data([5, 16, 0, 8] + "CapsLock".utf8), Data([6, 0, 0, 8] + "CapsLock".utf8)])
        frames.removeAll()
        input.release()
        print("中英键、重复事件、桌面菜单、旧主机快捷键和非 Mac 大写锁定通过")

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
        input.rotate(at: point, amount: 0, phase: .began)
        desktop.releaseControl()
        precondition(frames.count == 2, "窗口失焦时未结束双指旋转")
        input.rotate(at: point, amount: 6, phase: .changed)
        input.rotate(at: point, amount: 0, phase: .ended)
        let phases = try frames.map { (try JSONSerialization.jsonObject(with: $0) as! [String: Any])["phase"] as? String }
        precondition(phases == ["begin", "end"])
        frames.removeAll()
        input.magnify(at: point, amount: 0, phase: .began)
        desktop.forwardGestures = false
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
        desktop.releaseControl()
        desktop.releaseControl()
        precondition(frames.count == 1 && Array(frames[0][3...4]) == [8, 0])
        input.scroll(dx: 0, dy: 2, pixels: true, mods: 0, momentum: 1, continuous: true)
        desktop.releaseControl(pause: true)
        desktop.releaseControl()
        precondition(frames.count == 3 && Array(frames[2][3...4]) == [0, 3])
        for end in [frames[0], frames[2]] {
            for offset in [9, 13] {
                precondition(end.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Float.self) } == 0)
            }
        }
        frames.removeAll()
        input.scroll(dx: 0, dy: 1, pixels: false, mods: 0)
        input.release()
        precondition(frames.count == 1)
        frames.removeAll()
        let legacyInput = RemoteInput()
        var legacyFrames = [Data]()
        legacyInput.send = { data, _ in legacyFrames.append(data) }
        legacyInput.scroll(dx: 1, dy: 2, pixels: true, mods: 0, phase: 1, momentum: 2, continuous: true)
        legacyInput.release()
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
        binaryFrames.removeAll()
        binaryInput.rotate(at: point, amount: 0, phase: .began)
        binaryInput.cancelGestures()
        binaryInput.release()
        binaryInput.rotate(at: point, amount: 0, phase: .cancelled)
        precondition(binaryFrames.map { $0[1] } == [1, 4], "旋转中断只能发一次可靠结束帧")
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
        let change = CGEvent(keyboardEventSource: localSource, virtualKey: 57, keyDown: true)!
        change.type = .flagsChanged
        change.flags = []
        change.timestamp = 5_000_000_000
        let windowless = NSEvent(cgEvent: change)!
        input.macOSHost = true
        input.inputFeatures.insert("input-source")
        precondition(windowless.window == nil && !desktop.handleLocalKey(windowless) && frames.isEmpty)
        click()
        precondition(!desktop.requiresClick && frames.isEmpty)
        precondition(desktop.handleLocalKey(windowless) && frames == [sourceChange])
        frames.removeAll()
        input.macOSHost = false
        input.inputFeatures.remove("input-source")
        precondition(!desktop.handleLocalKey(windowless) && frames.isEmpty)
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
        print("手势模拟通过，含双指缩放、旋转、双击、五项桌面指令、首次点击接管及移出松键")
    }
}
