import AppKit
import Carbon

// 只遮住本机显示，不锁定登录会话、不改变亮度或显示器排列，也不拦截本机输入。
@MainActor
final class PrivacyCurtain: NSObject {
    private final class Cover: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
    private var panels: [Cover] = []
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var onExit: (() -> Void)?
    private static weak var shortcutTarget: PrivacyCurtain?
    private static let shortcutID = EventHotKeyID(signature: 0x43435056, id: 1)

    func prepare(excluding virtual: CGDirectDisplayID?, onExit: @escaping () -> Void) throws -> Set<CGWindowID> {
        guard panels.isEmpty, hotKey == nil else { throw MediaError("Privacy screen busy.") }
        self.onExit = onExit
        do {
            try installExitShortcut()
            let workspace = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
                workspace.addObserver(self, selector: #selector(screenChanged(_:)), name: name, object: nil)
            }
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(screenChanged(_:)), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(screenChanged(_:)), name: NSApplication.didChangeScreenParametersNotification, object: nil)
            for screen in NSScreen.screens {
                guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
                    throw MediaError("Display unavailable.")
                }
                if id == virtual { continue }
                let panel = Cover(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.hidesOnDeactivate = false
                panel.canHide = false
                panel.ignoresMouseEvents = true
                panel.hasShadow = false
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.level = .screenSaver
                panel.animationBehavior = .none
                panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
                panel.setFrame(screen.frame, display: false)
                panel.orderFrontRegardless()
                panels.append(panel)
                guard panel.frame == screen.frame, panel.windowNumber > 0, panel.isVisible else { throw MediaError("Display coverage unavailable.") }
            }
            let ids = Set(panels.map { CGWindowID($0.windowNumber) })
            guard !ids.isEmpty, ids.count == panels.count else { throw MediaError("No physical display available.") }
            return ids
        } catch {
            dismiss()
            throw error
        }
    }

    // 只有采集流已经成功排除所有遮罩窗口，才允许它们变为黑色。
    func reveal() throws {
        guard !panels.isEmpty, panels.allSatisfy({ $0.isVisible && $0.screen?.frame == $0.frame }) else {
            throw MediaError("Display layout changed.")
        }
        for panel in panels {
            let message = NSTextField(labelWithString: "CC 远程 · 防窥中    按 ⌃⌥⌘P 恢复本机显示")
            message.textColor = .lightGray
            message.font = .systemFont(ofSize: 15, weight: .medium)
            message.sizeToFit()
            message.setFrameOrigin(NSPoint(x: (panel.frame.width - message.frame.width) / 2, y: panel.frame.height / 2))
            panel.contentView?.addSubview(message)
            panel.backgroundColor = .black
            panel.displayIfNeeded()
        }
    }

    @objc private func screenChanged(_ notification: Notification) { onExit?() }

    func dismiss() {
        onExit = nil
        DistributedNotificationCenter.default().removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        for panel in panels { panel.orderOut(nil); panel.close() }
        panels.removeAll()
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        if Self.shortcutTarget === self { Self.shortcutTarget = nil }
        hotKey = nil
        handler = nil
    }

    private func installExitShortcut() throws {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard status == noErr, key.signature == 0x43435056, key.id == 1 else { return OSStatus(eventNotHandledErr) }
            Task { @MainActor in PrivacyCurtain.shortcutTarget?.onExit?() }
            return noErr
        }, 1, &spec, nil, &handler)
        guard installed == noErr,
              RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(controlKey | optionKey | cmdKey), Self.shortcutID,
                                  GetApplicationEventTarget(), 0, &hotKey) == noErr else {
            throw MediaError("Local exit shortcut unavailable.")
        }
        Self.shortcutTarget = self
    }
}
