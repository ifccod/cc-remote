// swiftc -DCC_UNIFIED macos/Sources/TailRemote/Bonjour.swift tests/macos/BonjourTests.swift -o /tmp/bonjour-tests
import Foundation

// 只模拟委托回调，覆盖所有会触发 Bonjour 网络操作的方法，不启动路径监视器。
private final class Browser: NetServiceBrowser {
    var searching = false
    override func searchForServices(ofType type: String, inDomain domain: String) {
        precondition(type == "_ccremote._tcp." && domain == "local.")
        searching = true
    }
    override func stop() { searching = false }
}

private final class Service: NetService {
    var published = false
    var resolving = false
    var records = [Data]()
    override var addresses: [Data]? { records }
    override func publish(options: NetService.Options) {
        precondition(options.isEmpty)
        if let data = txtRecordData() { precondition(NetService.dictionary(fromTXTRecord: data).isEmpty) }
        published = true
    }
    override func resolve(withTimeout timeout: TimeInterval) { resolving = true }
    override func stop() { published = false; resolving = false }
}

@main private final class BonjourTests: NSObject {
    private var connections = [String]()
    @objc func connect(_ note: Notification) { connections.append(note.object as! String) }

    @MainActor static func main() async throws {
        let client = BonjourDiscovery()
        let observer = BonjourTests()
        NotificationCenter.default.addObserver(observer, selector: #selector(connect), name: .init("CCRemoteConnect"), object: nil)
        defer { NotificationCenter.default.removeObserver(observer) }
        var links = [BonjourInterface]()
        client.readInterfaces = { links }
        var browsers = [Browser]()
        client.makeBrowser = { let browser = Browser(); browsers.append(browser); return browser }
        func service(_ name: String, _ port: Int32) -> Service {
            Service(domain: "local.", type: "_ccremote._tcp.", name: name, port: port)
        }
        var ads = [Service]()
        client.makeService = { name, port in
            let ad = service(name, Int32(port))
            ads.append(ad)
            return ad
        }
        client.setListeningPort(nil)
        client.setListeningPort(0)
        client.refresh()
        precondition(ads.isEmpty && browsers.isEmpty && client.message.contains("未接入"))
        client.setListeningPort(7456)
        client.setListeningPort(7456)
        precondition(ads.count == 1 && ads[0].port == 7456 && ads[0].published)
        precondition(ads[0].name.hasPrefix("CC 远程 · "))
        client.setListeningPort(8123)
        precondition(!ads[0].published && ads[1].published && ads[1].port == 8123)
        client.setListeningPort(nil)
        precondition(!ads[1].published)

        func address(_ ip: String) -> Data {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = UInt8(AF_INET)
            precondition(inet_pton(AF_INET, ip, &addr.sin_addr) == 1)
            return withUnsafeBytes(of: addr) { Data($0) }
        }
        links = [BonjourInterface(ip: 0xc0a80102, mask: 0xffffff00), BonjourInterface(ip: 0x0a000002, mask: 0)]
        precondition(BonjourInterface.localIP(for: "192.168.1.3", on: links) == links[0].ip)
        let overlap = links + [BonjourInterface(ip: 0xc0a80104, mask: 0xffffff00)]
        precondition(BonjourInterface.localIP(for: "192.168.1.3", on: overlap) == nil)
        for host in ["192.168.1.2", "192.168.2.3", "10.0.0.3", "100.64.0.1", "host.local", "::1"] {
            precondition(BonjourInterface.localIP(for: host, on: links) == nil)
        }
        func device(_ ips: [String], port: Int = 7444) -> NearbyMac? {
            NearbyMac(name: "Test", addresses: [Data([1])] + ips.map(address), port: port, interfaces: links)
        }
        for ip in ["0.0.0.0", "127.0.0.1", "8.8.8.8", "224.0.0.251", "100.64.0.1", "10.0.0.3",
                   "192.168.2.10", "192.168.1.0", "192.168.1.255", "192.168.1.2"] {
            precondition(device([ip]) == nil, ip)
        }
        for port in [-1, 0, 80, 7443, 17581, 65536] { precondition(device(["192.168.1.3"], port: port) == nil) }
        precondition(device(["192.168.1.3", "10.0.0.2"]) == nil)
        precondition(device(["8.8.8.8", "192.168.1.3"], port: 65535)?.address == "192.168.1.3:65535")
        client.refresh()
        let browser = browsers[0]
        precondition(browser.searching)
        func find(_ ip: String) -> Service {
            let peer = service("同名电脑", 8123)
            peer.records = [address(ip)]
            client.netServiceBrowser(browser, didFind: peer, moreComing: false)
            precondition(peer.resolving)
            client.netServiceDidResolveAddress(peer)
            return peer
        }
        let first = find("192.168.1.3"), second = find("192.168.1.4")
        let duplicate = find("192.168.1.4")
        precondition(client.devices.map(\.address) == ["192.168.1.3:8123", "192.168.1.4:8123"])
        precondition(observer.connections.isEmpty)
        let selected = client.devices[0]
        client.connect(selected)
        precondition(observer.connections == ["192.168.1.3:8123"])
        client.netServiceBrowser(browser, didRemove: first, moreComing: false)
        client.netServiceDidResolveAddress(first)
        client.netServiceBrowser(browser, didRemove: duplicate, moreComing: false)
        precondition(client.devices.map(\.address) == ["192.168.1.4:8123"] && !first.resolving)
        client.connect(selected)
        precondition(observer.connections.count == 1 && !second.resolving && !browser.searching)
        client.netServiceBrowser(browser, didFind: first, moreComing: false)
        client.netServiceDidResolveAddress(first)
        precondition(!first.resolving && client.devices.isEmpty)
        let current = browsers.last!
        client.netServiceBrowser(current, didFind: second, moreComing: false)
        client.netServiceDidResolveAddress(second)
        let oldDevice = client.devices[0]
        links = [BonjourInterface(ip: 0xac100102, mask: 0xffffff00)]
        client.connect(oldDevice)
        precondition(observer.connections.count == 1 && client.devices.isEmpty && !current.searching)
        precondition(device(["172.16.1.12"])?.address == "172.16.1.12:7444")
        client.netServiceBrowser(browsers.last!, didNotSearch: [NetService.errorCode: -65570])
        precondition(client.devices.isEmpty && client.message.contains("权限"))
        client.refresh()
        client.setListeningPort(8123)
        client.netService(ads.last!, didNotPublish: [NetService.errorCode: -65570])
        precondition(client.message.contains("权限") && !ads.last!.published)
        client.refresh()
        precondition(ads.last!.published && ads.last!.port == 8123)
        let lookup = BonjourDiscovery()
        lookup.readInterfaces = { links }
        lookup.makeBrowser = {
            let browser = Browser()
            browsers.append(browser)
            Task { @MainActor in
                for ip in ["172.16.1.12", "172.16.1.13"] {
                    let peer = service("同名电脑", 8123)
                    peer.records = [address(ip)]
                    lookup.netServiceBrowser(browser, didFind: peer, moreComing: false)
                    lookup.netServiceDidResolveAddress(peer)
                }
            }
            return browser
        }
        let chosen = try await lookup.chooseAddress { $0.last }
        precondition(chosen == "172.16.1.13:8123" && lookup.devices.isEmpty)
        let cancelled = try await lookup.chooseAddress { _ in nil }
        precondition(cancelled == nil && !browsers.last!.searching)
        do {
            _ = try await lookup.chooseAddress { choices in links = []; return choices.first }
            preconditionFailure("网络切换后不能继续连接")
        } catch { precondition((error as NSError).code == 2) }
        do {
            _ = try await lookup.chooseAddress { _ in preconditionFailure("无设备时不应弹出选择框") }
            preconditionFailure("没有局域网时应提示原因")
        } catch { precondition((error as NSError).code == 1) }
        precondition(observer.connections.count == 1)
        client.shutdown()
        client.setListeningPort(8000)
        precondition(ads.allSatisfy { !$0.published } && browsers.allSatisfy { !$0.searching })
        print("Bonjour 离线测试通过：发布与撤销、过滤、重名、去重、点选、消失、权限、断网与退出")
    }
}
