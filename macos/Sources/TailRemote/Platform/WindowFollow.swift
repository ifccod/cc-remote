import AppKit
import ApplicationServices

/// 控制端点开应用后，窗口若只在另一块屏上，算出该切到哪块屏。
enum WindowFollow {
    /// 每次检查前的等待；应用冷启动较慢，总计约 5 秒。
    static let delaysMs = [250, 250, 400, 700, 1000, 1200, 1200]
    /// 应用激活距最近一次远程操作超过这个秒数，视为与远程用户无关。
    static let inputWindow: TimeInterval = 4

    /// windows 按从前到后排列。当前屏已能看到窗口、或没有窗口时返回 nil。
    static func target(windows: [CGRect], current: CGDirectDisplayID,
                       displays: [(id: CGDirectDisplayID, bounds: CGRect)]) -> CGDirectDisplayID? {
        func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }
        var front: CGDirectDisplayID?
        for window in windows where window.width >= 80 && window.height >= 40 {
            let overlaps = displays.map { (id: $0.id, area: area(window.intersection($0.bounds))) }
            // 跨屏窗口在当前屏露出四分之一就算看得见。
            if let here = overlaps.first(where: { $0.id == current }), here.area >= area(window) * 0.25 { return nil }
            guard let best = overlaps.max(by: { $0.area < $1.area }), best.area > 0 else { continue }
            if best.id == current { return nil }
            front = front ?? best.id
        }
        return front
    }

    static func message(displayKey: String) -> String {
        "{\"type\":\"window-display\",\"id\":\"\(displayKey)\"}"
    }

    /// 只读窗口位置，不需要录屏权限，也不读标题。
    static func windows(of pid: pid_t) -> [CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { info in
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  info[kCGWindowLayer as String] as? Int == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
            return CGRect(dictionaryRepresentation: bounds)
        }
    }

    /// 点中的是 Dock 里的应用图标时，返回该应用的路径。应用已在最前时系统不发激活通知，只能靠这里。
    static func dockApp(at point: CGPoint) -> URL? {
        guard AXIsProcessTrusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        var hit: AXUIElement?
        var pid: pid_t = 0
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success, let hit,
              AXUIElementGetPid(hit, &pid) == .success,
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.dock" else { return nil }
        AXUIElementSetMessagingTimeout(hit, 0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(hit, kAXURLAttribute as CFString, &value) == .success,
              let url = value as? URL, url.pathExtension == "app" else { return nil }
        return url
    }
}
