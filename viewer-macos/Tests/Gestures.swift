import AppKit

// 仅记录数据通道帧，不启动会话、不注册事件监听、不向系统发送按键。
@main struct Gestures {
    @MainActor static func main() throws {
        let desktop = Desktop(frame: .zero)
        let input = desktop.input
        var frames = [Data]()
        input.send = { data, hover in
            precondition(!hover)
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
        let cases: [(CGFloat, CGFloat, String)] = [(-1, 0, "ArrowLeft"), (1, 0, "ArrowRight"),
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
        checkKeys("ArrowLeft")
        input.scroll(dx: 1, dy: 2, pixels: true, mods: 0)
        precondition(frames.count == 1 && frames[0].first == 4)
        print("手势模拟通过：缩放阶段与释放、三四指四向轻扫、AppKit 方向及去重、Control 保留、滚动")
    }
}
