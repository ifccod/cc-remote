import AppKit

// 主机端管理已记住的设备。控制端用口令登录后可以直接被记住；
// 其他情况（旧控制端、Tailscale）仍要在本机界面核对配对码。
@MainActor
final class PairingPrompt: NSObject {
    private let host: HostController
    private let notice = RememberedNotice()
    private var observers = [NSObjectProtocol]()

    init(host: HostController) {
        self.host = host
        super.init()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .tailRemotePairingPending, object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo ?? [:]
            MainActor.assumeIsolated { self?.present(info) }
        })
        observers.append(center.addObserver(forName: .tailRemotePairingChanged, object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo ?? [:]
            MainActor.assumeIsolated {
                // 请求已在别处确认、拒绝或过期时收起对应弹窗。
                if let id = info["requestID"] as? String { NonModalAlert.dismiss(tag: Self.tag(id)) }
                guard let self, let id = info["deviceID"] as? String else { return }
                if info["action"] as? String == "revoked" { self.notice.remove(id) }
                if info["action"] as? String == "remembered", let device = self.host.pairing.device(id: id) {
                    self.notice.add(device) { [weak self] in
                        guard let self else { return }
                        Self.confirmRemoval(of: device, host: self.host)
                    }
                }
            }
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
        alert.messageText = "记住「\(name)」？"
        alert.informativeText = """
        只有当控制端屏幕显示相同的配对码时才允许。允许后，这台设备以后连接无需口令，可随时在菜单栏「已记住的设备」中移除。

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

    // 菜单栏子菜单：列出已记住的设备，点选后二次确认移除。
    func menuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "已记住的设备", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let devices = host.pairedDevices
        if host.pairing.loading {
            submenu.addItem(withTitle: "正在读取钥匙串，请查看系统授权提示。", action: nil, keyEquivalent: "")
        } else if !host.pairing.ready {
            submenu.addItem(withTitle: "配对身份不可用，重新读取钥匙串…", action: #selector(reloadPairing), keyEquivalent: "").target = self
        } else if devices.isEmpty {
            submenu.addItem(withTitle: "暂无。用口令连接过的设备会列在这里。", action: nil, keyEquivalent: "")
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        for device in devices {
            let entry = submenu.addItem(withTitle: "移除「\(device.name)」… · \(formatter.string(from: device.pairedAt)) 记住",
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
        Self.confirmRemoval(of: device, host: host)
    }

    static func confirmRemoval(of device: PairingDevice, host: HostController, done: @escaping @MainActor () -> Void = {}) {
        let alert = NSAlert()
        alert.messageText = "移除「\(device.name)」？"
        alert.informativeText = "正在进行的远程会话会立即断开，下次从局域网连接要重新输口令。\n\n知道口令的人仍可以再连上来。不认识这台设备的话，请同时重置口令。\n\n如果它登录了同一个 Tailscale 账号，仍能不用口令从 Tailscale 连接。要彻底断开，请在 Tailscale 后台移除它。"
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        alert.addButton(withTitle: "只移除").hasDestructiveAction = true
        alert.addButton(withTitle: "移除并重置口令").hasDestructiveAction = true
        NonModalAlert.present(alert, tag: "pairing-revoke-" + device.id, onResponse: { response in
            // 弹窗开着时设备可能已在别处移除，这不算失败。
            let forget = { host.pairing.device(id: device.id) == nil || host.revokePairing(deviceID: device.id) }
            if response == .alertSecondButtonReturn {
                finish(forget() ? nil : "没能移除这台设备，请检查钥匙串授权后重试。", done)
            } else if response == .alertThirdButtonReturn {
                host.resetPasscode(thenForget: forget) { finish($0, done) }
            }
        })
    }

    /// 没有已记住的设备时直接重置，不多问。
    static func confirmReset(host: HostController, done: @escaping @MainActor () -> Void) {
        let count = host.pairedDevices.count
        guard count > 0 else { host.resetPasscode { finish($0, done) }; return }
        let alert = NSAlert()
        alert.messageText = "重置口令？"
        alert.informativeText = "已记住 \(count) 台设备。只重置口令的话，它们以后仍不用口令就能连接。口令可能被别人知道时，请一起移除。"
        alert.addButton(withTitle: "重置并移除所有设备").keyEquivalent = "\r"
        alert.addButton(withTitle: "只重置口令")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        NonModalAlert.present(alert, tag: "passcode-reset", onResponse: { response in
            if response == .alertFirstButtonReturn {
                host.resetPasscode(thenForget: { host.revokeAllPairings() }) { finish($0, done) }
            } else if response == .alertSecondButtonReturn {
                host.resetPasscode { finish($0, done) }
            }
        })
    }

    private static func finish(_ error: String?, _ done: @MainActor () -> Void) {
        done()
        guard let error else { return }
        let failed = NSAlert()
        failed.messageText = "没有全部完成"
        failed.informativeText = error
        NonModalAlert.present(failed)
    }
}

/// 右上角小窗：有新设备被记住时出现。不抢焦点，留到有人处理，主机旁没人时回来也能看到。
@MainActor
final class RememberedNotice {
    private var panel: NSPanel?
    private let rows = HubTheme.makeStack(orientation: .vertical, alignment: .width, spacing: 10)
    private var views: [(id: String, view: NSView)] = []

    func add(_ device: PairingDevice, onRemove: @escaping () -> Void) {
        remove(device.id)
        let text = HubTheme.makeLabel("已记住「\(device.name)」，以后连接不用口令", size: 12.5, singleLine: false)
        text.preferredMaxLayoutWidth = 300
        let buttons = HubTheme.makeStack([
            ModernButton(variant: .secondary, compact: true, title: "移除…", onClick: onRemove),
            ModernButton(variant: .secondary, compact: true, title: "知道了") { [weak self] in self?.remove(device.id) },
            HubTheme.makeSpacer(priority: .init(1))], orientation: .horizontal, alignment: .centerY, spacing: 8)
        let row = HubTheme.makeStack([text, buttons], orientation: .vertical, alignment: .leading, spacing: 8)
        views.append((device.id, row))
        rows.addArrangedSubview(row)
        // ponytail: 最多留 5 条，更早的在「已记住的设备」列表里仍能看到。
        if views.count > 5 { remove(views[0].id) }
        layout()
    }

    func remove(_ id: String) {
        views.filter { $0.id == id }.forEach { $0.view.removeFromSuperview() }
        views.removeAll { $0.id == id }
        layout()
    }

    private func layout() {
        guard !views.isEmpty else { panel?.orderOut(nil); return }
        let panel = self.panel ?? make()
        self.panel = panel
        rows.layoutSubtreeIfNeeded()
        let size = NSSize(width: 332, height: rows.fittingSize.height + 28)
        guard let area = (NSScreen.screens.first ?? NSScreen.main)?.visibleFrame else { return }
        panel.setFrame(NSRect(x: area.maxX - size.width - 14, y: area.maxY - size.height - 14, width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
    }

    private func make() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        let back = NSVisualEffectView()
        back.material = .popover
        back.state = .active
        back.wantsLayer = true
        back.layer?.cornerRadius = 14
        back.layer?.cornerCurve = .continuous
        back.layer?.masksToBounds = true
        back.addSubview(rows)
        rows.pinEdges(to: back, horizontal: 16, vertical: 14)
        panel.contentView = back
        return panel
    }
}

/// 共享卡片底部：停在 Tailscale 标签时也能看到口令；列出已记住的设备，可直接移除。
@MainActor
final class RememberedDevicesView {
    let view = HubTheme.makeStack(orientation: .vertical, alignment: .width, spacing: 8)
    var onRemove: ((PairingDevice) -> Void)?
    private var shown: (devices: [PairingDevice], passcode: String?)?

    func update(devices: [PairingDevice], passcode: String?) {
        if let shown, shown.devices == devices, shown.passcode == passcode { return }
        shown = (devices, passcode)
        view.arrangedSubviews.forEach { $0.removeFromSuperview() }
        view.isHidden = devices.isEmpty && passcode == nil
        guard !view.isHidden else { return }
        let gap = NSView()
        gap.translatesAutoresizingMaskIntoConstraints = false
        gap.pinSize(height: 6)
        view.addArrangedSubview(gap)
        view.addArrangedSubview(HubTheme.makeDivider(alpha: 0.45))
        if let passcode {
            let code = HubTheme.makeLabel(passcode, size: 15, weight: .semibold, monospaced: true)
            code.isSelectable = true
            let note = HubTheme.makeLabel("同一网络的设备用它连接", size: 12, color: .secondaryLabelColor)
            view.addArrangedSubview(HubTheme.makeStack([HubTheme.makeLabel("口令", size: 12, color: .secondaryLabelColor), code, note],
                                                       orientation: .horizontal, alignment: .firstBaseline, spacing: 8))
        }
        guard !devices.isEmpty else { return }
        view.addArrangedSubview(HubTheme.makeLabel("已记住的设备（连接不用口令）", size: 12, weight: .medium, color: .secondaryLabelColor))
        for device in devices.sorted(by: { $0.pairedAt > $1.pairedAt }) {
            let name = HubTheme.makeLabel(device.name, size: 13)
            name.lineBreakMode = .byTruncatingMiddle
            name.toolTip = "设备指纹 " + PairingPrompt.shortFingerprint(device.fingerprint)
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let date = HubTheme.makeLabel(device.pairedAt.formatted(date: .numeric, time: .shortened), size: 11.5, color: .secondaryLabelColor)
            let button = ModernButton(variant: .secondary, compact: true, title: "移除…") { [weak self] in self?.onRemove?(device) }
            button.customAccessibilityLabel = "移除 " + device.name
            view.addArrangedSubview(HubTheme.makeStack([name, HubTheme.makeSpacer(priority: .init(1)), date, button],
                                                       orientation: .horizontal, alignment: .centerY, spacing: 10))
        }
    }
}
