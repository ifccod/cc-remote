#if CC_UNIFIED
import AppKit
import Network

// 直连 HTTP 目前只监听 IPv4。只允许同一广播网段的私网或链路本地单播地址。
struct BonjourInterface: Equatable {
    let ip: UInt32
    let mask: UInt32

    static func current() -> [Self] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var result: [Self] = []
        var item = list
        while let entry = item?.pointee {
            item = entry.ifa_next
            guard let addr = entry.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr.bigEndian }
            let flags = Int32(entry.ifa_flags)
            let required = IFF_UP | IFF_RUNNING | IFF_BROADCAST
            var mask: UInt32 = 0
            if flags & required == required, flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0, let netmask = entry.ifa_netmask {
                mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr.bigEndian }
            }
            // 隧道等接口仅用于排除本机，不参与发现目标的网段匹配。
            result.append(Self(ip: ip, mask: mask))
        }
        return result
    }

    static func isLocal(_ ip: UInt32) -> Bool {
        ip >> 24 == 10 || ip >> 20 == 0xac1 || ip >> 16 == 0xc0a8 || ip >> 16 == 0xa9fe
    }

    // 只有目标明确属于唯一的本机局域网接口时，才允许提前结束候选收集。
    static func localIP(for host: String, on interfaces: [Self]) -> UInt32? {
        var ip = in_addr()
        guard inet_pton(AF_INET, host, &ip) == 1 else { return nil }
        let target = ip.s_addr.bigEndian
        guard !interfaces.contains(where: { $0.ip == target }) else { return nil }
        let matches = interfaces.filter { $0.contains(target) }
        return matches.count == 1 ? matches[0].ip : nil
    }

    var usable: Bool { mask != 0 && Self.isLocal(ip) }

    func contains(_ address: UInt32) -> Bool {
        usable && Self.isLocal(address) && address & mask == ip & mask &&
            address & ~mask != 0 && address & ~mask != ~mask
    }
}

struct NearbyMac: Equatable {
    let name: String
    let ip: UInt32
    let port: UInt16
    var host: String { [24, 16, 8, 0].map { String((ip >> $0) & 255) }.joined(separator: ".") }
    var address: String { host + ":\(port)" }

    func reachable(on interfaces: [BonjourInterface]) -> Bool {
        !interfaces.contains { $0.ip == ip } && interfaces.contains { $0.contains(ip) }
    }

    init?(name: String, addresses: [Data], port: Int, interfaces: [BonjourInterface]) {
        guard let port = UInt16(exactly: port), port >= 1024, port != 7443, port != 17581 else { return nil }
        let ips = addresses.compactMap { data -> UInt32? in
            guard data.count >= MemoryLayout<sockaddr_in>.size else { return nil }
            let raw = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
            guard raw.sin_family == AF_INET, raw.sin_len == MemoryLayout<sockaddr_in>.size else { return nil }
            return raw.sin_addr.s_addr.bigEndian
        }
        guard !ips.contains(where: { ip in interfaces.contains { $0.ip == ip } }),
              let ip = ips.first(where: { ip in interfaces.contains { $0.contains(ip) } }) else { return nil }
        let safe = name.components(separatedBy: .controlCharacters.union(.newlines)).joined().trimmingCharacters(in: .whitespaces)
        self.name = safe.isEmpty ? "Mac" : String(safe.prefix(63))
        self.ip = ip
        self.port = port
    }
}

// NetService 和浏览器在创建它们的主运行循环上回调，路径变化也投递到主队列。
final class BonjourDiscovery: NSObject, NetServiceDelegate, NetServiceBrowserDelegate {
    @MainActor static let shared = BonjourDiscovery()
    static let type = "_ccremote._tcp."
    var readInterfaces = BonjourInterface.current
    var makeBrowser = { NetServiceBrowser() }
    var makeService = { (name: String, port: UInt16) in
        NetService(domain: "local.", type: BonjourDiscovery.type, name: name, port: Int32(port))
    }
    // 每次启动生成临时名称，不发布 TXT、口令、用户名或硬件标识。
    private let alias = "CC 远程 · " + UUID().uuidString.prefix(6)
    private var publication: NetService?
    private var listeningPort: UInt16?
    private var terminated = false
    private var browser: NetServiceBrowser?
    private var monitor: NWPathMonitor?
    private var services = [ObjectIdentifier: NetService]()
    private var resolved = [ObjectIdentifier: NearbyMac]()
    private var interfaces = [BonjourInterface]()
    private var browseError: String?
    private var publishError: String?
    var onChange: (() -> Void)?

    var devices: [NearbyMac] {
        var seen = Set<String>()
        return resolved.values.sorted { ($0.name, $0.address) < ($1.name, $1.address) }
            .filter { seen.insert($0.address).inserted }
    }
    var message: String {
        if let error = browseError ?? publishError { return error }
        if !interfaces.contains(where: \.usable) {
            return "未接入可用的局域网。可手动输入地址。"
        }
        let hint = devices.isEmpty ? "暂未发现设备，请在对方 Mac 上启用直连。" : "首次连接需输入对方「直连网络」卡片上的访问口令。"
        if let publication { return "本机显示为 \(publication.name)。\(hint)" }
        return hint
    }

    func setListeningPort(_ port: UInt16?) {
        guard !terminated else { return }
        listeningPort = port
        if let publication, publication.port == Int(port ?? 0) { return }
        publication?.delegate = nil
        publication?.stop()
        publication = nil
        publishError = nil
        defer { onChange?() }
        guard let port, port != 0 else { return }
        let service = makeService(String(alias), port)
        publication = service
        service.delegate = self
        service.publish(options: [])
    }

    func netServiceDidPublish(_ sender: NetService) {
        if sender === publication { onChange?() }
    }
    func netService(_ sender: NetService, didNotPublish error: [String: NSNumber]) {
        guard sender === publication else { return }
        sender.delegate = nil
        sender.stop()
        publication = nil
        publishError = Self.failure(error)
        onChange?()
    }

    func startBrowsing() {
        guard monitor == nil, !terminated else { return }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] _ in
            guard let self, let monitor, self.monitor === monitor else { return }
            self.refresh()
        }
        monitor.start(queue: .main)
    }

    func refresh() {
        guard !terminated else { return }
        clearBrowser()
        interfaces = readInterfaces()
        if publication == nil { setListeningPort(listeningPort) }
        if interfaces.contains(where: \.usable) {
            let browser = makeBrowser()
            self.browser = browser
            browser.delegate = self
            browser.searchForServices(ofType: Self.type, inDomain: "local.")
        }
        onChange?()
    }

    private func clearBrowser() {
        browser?.delegate = nil
        browser?.stop()
        browser = nil
        browseError = nil
        for service in services.values { service.delegate = nil; service.stop() }
        services.removeAll()
        resolved.removeAll()
    }

    func stopBrowsing() {
        monitor?.cancel()
        monitor = nil
        clearBrowser()
        onChange = nil
    }

    func shutdown() {
        stopBrowsing()
        setListeningPort(nil)
        terminated = true
    }

    private static func failure(_ error: [String: NSNumber]) -> String {
        switch error[NetService.errorCode]?.intValue {
        case -65555, -65570, -65571, -72008: return "未获本地网络访问权限。请检查系统设置中的“本地网络”。"
        default: return "Bonjour 不可用。请检查本地网络权限，或手动输入地址。"
        }
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch error: [String: NSNumber]) {
        guard browser === self.browser else { return }
        clearBrowser()
        browseError = Self.failure(error)
        onChange?()
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard browser === self.browser, services[ObjectIdentifier(service)] == nil else { return }
        services[ObjectIdentifier(service)] = service
        service.delegate = self
        service.resolve(withTimeout: 5)
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard browser === self.browser else { return }
        let key = ObjectIdentifier(service)
        // 移除通知可能带回不同实例。优先按实例匹配，再按 DNS-SD 服务全名匹配。
        guard let id = services[key] != nil ? key : services.first(where: {
            $0.value.name == service.name && $0.value.type == service.type && $0.value.domain == service.domain
        })?.key else { return }
        services[id]?.delegate = nil
        services.removeValue(forKey: id)?.stop()
        resolved.removeValue(forKey: id)
        onChange?()
    }
    func netServiceDidResolveAddress(_ sender: NetService) {
        let id = ObjectIdentifier(sender)
        guard services[id] === sender else { return }
        resolved[id] = NearbyMac(name: sender.name, addresses: sender.addresses ?? [], port: sender.port, interfaces: interfaces)
        onChange?()
    }
    func netService(_ sender: NetService, didNotResolve error: [String: NSNumber]) {
        let id = ObjectIdentifier(sender)
        guard services[id] === sender else { return }
        resolved[id] = nil
        if error[NetService.errorCode]?.intValue != -72007 { browseError = Self.failure(error) }
        onChange?()
    }

    private func current(_ device: NearbyMac) -> Bool {
        resolved.values.contains(device) && device.reachable(on: readInterfaces())
    }

    // 每个连接窗口独立查找，不依赖主窗口是否打开，也不接触访问口令。
    @MainActor func chooseAddress(select: ([NearbyMac]) async -> NearbyMac?) async throws -> String? {
        refresh()
        defer { stopBrowsing() }
        for _ in 0..<10 {
            guard browser != nil else { break }
            try await Task.sleep(nanoseconds: 500_000_000)
            if !resolved.isEmpty { break }
        }
        try Task.checkCancellation()
        let choices = devices
        guard !choices.isEmpty else {
            throw NSError(domain: "CCRemoteNearby", code: 1, userInfo: [NSLocalizedDescriptionKey: message + " 也可粘贴对方复制的直连链接。"])
        }
        guard let selected = await select(choices) else { return nil }
        try Task.checkCancellation()
        guard choices.contains(selected), current(selected) else {
            throw NSError(domain: "CCRemoteNearby", code: 2, userInfo: [NSLocalizedDescriptionKey: "设备已离线或网络已切换，请重新查找。"])
        }
        return selected.address
    }

    @MainActor static func confirm(_ choices: [NearbyMac], in window: NSWindow) async -> NearbyMac? {
        let alert = NSAlert()
        alert.messageText = choices.count == 1 ? "连接这台 Mac？" : "选择要连接的 Mac"
        let hint = "请核对对方的直连地址。访问口令只会发送给你确认的设备。"
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 28))
        if choices.count == 1 {
            alert.informativeText = "\(choices[0].address) · \(choices[0].name)\n\n\(hint)"
        } else {
            alert.informativeText = hint
            picker.setAccessibilityLabel("附近的 Mac")
            for device in choices { picker.addItem(withTitle: "\(device.address) · \(device.name)") }
            alert.accessoryView = picker
        }
        alert.addButton(withTitle: "连接")
        alert.addButton(withTitle: "取消")
        guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return nil }
        let index = choices.count == 1 ? 0 : picker.indexOfSelectedItem
        return choices.indices.contains(index) ? choices[index] : nil
    }

    func connect(_ device: NearbyMac) {
        guard current(device) else { refresh(); return }
        NotificationCenter.default.post(name: Notification.Name("CCRemoteConnect"), object: device.address)
    }
}
#endif
