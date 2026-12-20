import AppKit

// 主机端配对确认与可信设备管理。确认只能在本机界面完成，控制端只能发起请求。
@MainActor
final class PairingPrompt: NSObject {
    private let host: HostController
    private var observers = [NSObjectProtocol]()

    init(host: HostController) {
        self.host = host
        super.init()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .tailRemotePairingPending, object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo ?? [:]
            MainActor.assumeIsolated { self?.present(info) }
        })
        observers.append(center.addObserver(forName: .tailRemotePairingChanged, object: nil, queue: .main) { note in
            // 请求已在别处确认、拒绝或过期时收起对应弹窗。
            guard let id = note.userInfo?["requestID"] as? String else { return }
            MainActor.assumeIsolated { NonModalAlert.dismiss(tag: Self.tag(id)) }
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private static func tag(_ requestID: String) -> String { "pairing-" + requestID }

    // 指纹只显示前 16 位分组，便于和控制端屏幕逐段核对。
    static func shortFingerprint(_ value: String) -> String {
        let hex = value.filter(\.isHexDigit).uppercased().prefix(16)
        return stride(from: 0, to: hex.count, by: 4).map { i -> String in
            let start = hex.index(hex.startIndex, offsetBy: i)
            return String(hex[start..<hex.index(start, offsetBy: min(4, hex.count - i))])
        }.joined(separator: " ")
    }

    func present(_ info: [AnyHashable: Any]) {
        guard let requestID = info["requestID"] as? String, let code = info["code"] as? String else { return }
        let name = (info["name"] as? String).map { String($0.prefix(80)) } ?? "未命名设备"
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.icon = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: nil)
        alert.messageText = "允许「\(name)」成为可信设备？"
        alert.informativeText = """
        只有当控制端屏幕显示相同的配对码时才允许。允许后，这台设备以后连接无需口令，可随时在菜单栏「可信设备」中撤销。

        设备指纹 \(Self.shortFingerprint(info["fingerprint"] as? String ?? ""))
        """
        let label = NSTextField(labelWithString: code)
        label.font = .monospacedSystemFont(ofSize: 30, weight: .semibold)
        label.alignment = .center
        label.setAccessibilityLabel("配对码 " + code.map(String.init).joined(separator: " "))
        label.frame = NSRect(x: 0, y: 0, width: 260, height: 40)
        alert.accessoryView = label
        // 默认按钮是拒绝，避免顺手回车就把陌生设备加为可信。
        alert.addButton(withTitle: "拒绝").keyEquivalent = "\r"
        alert.addButton(withTitle: "配对码一致，允许").keyEquivalent = ""
        NonModalAlert.present(alert, tag: Self.tag(requestID), onResponse: { [weak self] response in
            guard let self else { return }
            if response == .alertSecondButtonReturn {
                do { _ = try self.host.confirmPairing(requestID: requestID) }
                catch {
                    let failed = NSAlert()
                    failed.messageText = "配对未完成"
                    failed.informativeText = (error as? PlatformError)?.status == 503 ? error.localizedDescription : "请求可能已过期，请在控制端重新发起。"
                    NonModalAlert.present(failed)
                }
            } else {
                self.host.rejectPairing(requestID: requestID)
            }
        })
    }

    // 菜单栏子菜单：列出可信设备，点选后二次确认撤销。
    func menuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "可信设备", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let devices = host.pairedDevices
        if host.pairing.loading {
            submenu.addItem(withTitle: "正在读取钥匙串，请查看系统授权提示。", action: nil, keyEquivalent: "")
        } else if !host.pairing.ready {
            submenu.addItem(withTitle: "配对身份不可用，重新读取钥匙串…", action: #selector(reloadPairing), keyEquivalent: "").target = self
        } else if devices.isEmpty {
            submenu.addItem(withTitle: "暂无。控制端连接后可发起配对。", action: nil, keyEquivalent: "")
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        for device in devices {
            let entry = submenu.addItem(withTitle: "撤销「\(device.name)」… · \(formatter.string(from: device.pairedAt)) 配对",
                                        action: #selector(revoke(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = device.id
        }
        item.submenu = submenu
        return item
    }

    @objc private func reloadPairing() {
        Task { [host] in await host.pairing.load() }
    }

    @objc private func revoke(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let device = host.pairedDevices.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "撤销「\(device.name)」？"
        alert.informativeText = "撤销后，这台设备正在进行的远程会话会立即断开，以后需要重新输入口令或重新配对。"
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        alert.addButton(withTitle: "撤销").hasDestructiveAction = true
        NonModalAlert.present(alert, tag: "pairing-revoke-" + id, onResponse: { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            guard let self else { return }
            if !self.host.revokePairing(deviceID: id) {
                let failed = NSAlert()
                failed.messageText = "撤销未完成"
                failed.informativeText = "请检查钥匙串授权并重新确认可信设备列表。"
                NonModalAlert.present(failed)
            }
        })
    }
}
