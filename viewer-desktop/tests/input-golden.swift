// 用 Mac 控制端的 Input.swift 生成 input-golden.txt，供 unit.cpp 核对字节。
// swiftc viewer-macos/Input.swift macos/Sources/TailRemote/Platform/MacKeyCodes.swift viewer-desktop/tests/input-golden.swift -parse-as-library
import AppKit

@main enum Golden {
    static func main() {
        let input = RemoteInput()
        input.send = { data, replaceable in
            print(data.map { String(format: "%02x", $0) }.joined(), replaceable ? 1 : 0)
        }
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        input.pointer(p(0.25, 0.5), mods: 0)
        input.pointer(p(-1, 2), mods: 9)
        input.pointer(p(0.1, 0.9), mods: 1, button: 0, down: true)
        input.pointer(p(0.2, 0.8), mods: 1)
        input.pointer(p(0.2, 0.8), mods: 0, button: 0, down: false)
        input.pointer(p(0.2, 0.8), mods: 0, button: 2, down: false) // 没按下过，不发
        input.key(0, down: true, mods: 0)                 // KeyA
        input.key(0, down: true, mods: 0, repeated: true)
        input.key(0, down: false, mods: 0)
        input.key(123, down: true, mods: 2)               // ArrowLeft
        input.scroll(dx: -1, dy: 2.5, pixels: false, mods: 4)
        input.inputFeatures = ["wheel-phase"]
        input.scroll(dx: 0, dy: -1, pixels: false, mods: 0)
        input.pointer(p(0.3, 0.3), mods: 0, button: 1, down: true)
        input.release()                                   // 松开 ArrowLeft 和中键
    }
}
