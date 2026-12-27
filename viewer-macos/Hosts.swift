import Foundation

/// 每台主机各自记住的画面和声音设置。键鼠与剪贴板选项对所有主机通用，见 InputPref。
public struct HostSettings: Codable, Equatable {
    public enum Quality: String, Codable, CaseIterable {
        case smooth, balanced, sharp
        public var title: String {
            switch self {
            case .smooth: return "流畅"
            case .balanced: return "均衡"
            case .sharp: return "清晰"
            }
        }
        public var hint: String {
            switch self {
            case .smooth: return "最省流量"
            case .balanced: return "日常推荐"
            case .sharp: return "原始分辨率，局域网推荐"
            }
        }
    }
    public static let rates = [0, 30, 60, 90, 120]
    public static let codecs = ["", "H265", "H264"]
    public static let caps = [0, 3, 5, 10, 15, 25, 35, 50]
    public static let rateTitles = rates.map { $0 == 0 ? "自动" : "\($0) fps" }
    public static let codecTitles = ["自动", "H.265", "H.264"]
    public static let capTitles = caps.map { $0 == 0 ? "跟随画质" : "\($0) Mbps" }

    public var quality = Quality.balanced
    public var fps = 0        // 0 为自动
    public var codec = ""     // 空为自动
    public var bitrate = 0    // 上限 Mbps，0 为跟随画质
    public var sound = true
    public var displayID: String? // 空为主显示器，只记用户自己选的物理屏
    public init() {}
}

/// 连过或设置过的主机。只记地址、名称和设置，不记口令。一台主机一条，可以有多个地址。
public struct KnownHost: Codable, Equatable {
    public struct Screen: Codable, Equatable { public let id, name: String }
    public var origin: String // 上次用的地址
    public var name = ""
    public var platform: String?
    public var lastConnected: Date? // 空表示只改过设置，还没连上过
    public var settings: HostSettings?
    public var screens: [Screen]?
    public var paired: Bool?        // 上次连接时是否已配对，只用于显示
    public var askedPairing: Bool?  // 已经提示过一次配对
    public var fingerprint: String? // 核实过的主机公钥指纹，以此认出是同一台；没记住的 HTTP 主机没有
    public var others: [String]?    // 连上过的其他地址
    public var lan: [String]?       // 主机自己报的局域网地址，不一定连过

    public var used: [String] { Self.unique([origin] + (others ?? [])) }
    public var origins: [String] { Self.unique(used + (lan ?? [])) }
    private static func unique(_ list: [String]) -> [String] { var seen = Set<String>(); return list.filter { seen.insert($0).inserted } }

    /// 并入同一台主机的另一条记录，已有的内容以自己的为准。
    fileprivate mutating func absorb(_ old: KnownHost) {
        others = Self.unique(used + old.used).filter { $0 != origin }
        if name.isEmpty { name = old.name }
        platform = platform ?? old.platform
        lastConnected = [lastConnected, old.lastConnected].compactMap { $0 }.max()
        settings = settings ?? old.settings
        screens = screens ?? old.screens
        askedPairing = askedPairing ?? old.askedPairing
        lan = lan ?? old.lan
    }

    /// 旧版本每个地址各记一条，按指纹合起来，以最近用过的为准。
    static func merged(_ list: [KnownHost], prints: [String: String]) -> [KnownHost] {
        var out: [KnownHost] = []
        for var host in list.sorted(by: { ($0.lastConnected ?? .distantPast) > ($1.lastConnected ?? .distantPast) }) {
            // 没记住的 HTTP 主机，指纹只是它自己说的，不能用来合并。
            if host.fingerprint == nil, host.paired == true || host.origin.hasPrefix("https:") { host.fingerprint = prints[host.origin] }
            if let print = host.fingerprint, let i = out.firstIndex(where: { $0.fingerprint == print }) { out[i].absorb(host) } else { out.append(host) }
        }
        return out
    }

    /// 刚连上的排到最前。这个地址从此只属于它，别的主机若只有这一个地址就去掉。
    /// claimed 是主机自报的指纹，没核实，只用来认出这个地址已经换了一台主机。
    static func recorded(_ new: KnownHost, claimed: String?, in list: [KnownHost]) -> [KnownHost] {
        var new = new, rest: [KnownHost] = []
        for var host in list {
            let same = new.fingerprint != nil && host.fingerprint == new.fingerprint
                || host.origin == new.origin && (host.fingerprint == nil || new.fingerprint == nil && host.fingerprint == claimed)
                || new.fingerprint != nil && host.fingerprint == nil && host.name == new.name && new.lan?.contains(host.origin) == true
            if same { new.absorb(host); continue }
            host.others = host.others?.filter { $0 != new.origin }
            if host.origin == new.origin {
                guard let next = host.others?.first else { continue }
                (host.origin, host.others) = (next, Array(host.others!.dropFirst()))
            }
            rest.append(host)
        }
        return [new] + rest
    }
}

/// 选线路：局域网优先，其次 Tailscale，再次其他。
public enum Routes {
    static func rank(_ origin: String) -> Int {
        guard let url = URL(string: origin), let host = url.host else { return 2 }
        if Tailnet.matches(host) { return 1 }
        let n = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard n.count == 4, let a = n[0], let b = n[1], n[2] != nil, n[3] != nil else { return 2 }
        if a == 100, (64...127).contains(b) { return 1 }
        return url.scheme == "http" && (a == 10 || a == 192 && b == 168 || a == 172 && (16...31).contains(b)) ? 0 : 2
    }
    public static func name(_ origin: String) -> String? { [0: "局域网", 1: "Tailscale"][rank(origin)] }

    /// 主机报来的地址，只收局域网的。
    static func lan(_ urls: [String]) -> [String] {
        Array(urls.compactMap { try? Endpoint($0, code: "") }.filter { $0.token.isEmpty }.map(\.origin.absoluteString).filter { rank($0) == 0 }.prefix(8))
    }

    /// 主面板显示用：局域网里能连就报局域网。Tailscale 没有单独查，不知道时是空的。
    public static func reach(_ host: KnownHost) async -> (reach: HostBook.Reach, route: String?)? {
        if host.paired == true, let hit = await race(host.origins.filter { rank($0) == 0 }).first { return (hit.reach, name(hit.origin)) }
        if host.used.contains(where: { rank($0) == 1 }) { return nil }
        return await HostBook.probe(host.origin).map { ($0, $0 == .offline ? nil : name(host.origin)) }
    }

    /// 能连的地址，最该用的在前；都没应答就是空的。别的线路先应答时，最多再等局域网 grace 秒。
    public static func race(_ origins: [String], grace: Double = 0.6,
                            probe: @escaping @Sendable (String) async -> HostBook.Reach = { await HostBook.probe($0) ?? .online(ms: nil) }) async -> [(origin: String, reach: HostBook.Reach)] {
        var found: [(origin: String, reach: HostBook.Reach)] = [], lanLeft = origins.filter { rank($0) == 0 }.count
        await withTaskGroup(of: (String, HostBook.Reach)?.self) { group in
            for origin in origins { group.addTask { (origin, await probe(origin)) } }
            for await result in group {
                guard let (origin, reach) = result else { break } // 等够了
                if rank(origin) == 0 { lanLeft -= 1 }
                if reach != .offline {
                    if found.isEmpty, rank(origin) > 0 { group.addTask { try? await Task.sleep(nanoseconds: UInt64(grace * 1e9)); return nil } }
                    found.append((origin, reach))
                    if rank(origin) == 0 { break }
                }
                if lanLeft == 0, !found.isEmpty { break }
            }
            group.cancelAll()
        }
        return found.sorted { rank($0.origin) < rank($1.origin) }
    }
}

@MainActor public enum HostBook {
    public static let didChange = Notification.Name("CCRemoteHostsChanged")
    static let key = "CCRemoteViewer.hosts"
    static var defaults = UserDefaults.standard
    /// 自检时用空的临时记录，不读写用户自己的。
    public static func useScratch() { defaults = UserDefaults(suiteName: "cc-hosts-scratch-\(ProcessInfo.processInfo.processIdentifier)")! }

    public static var all: [KnownHost] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([KnownHost].self, from: $0) } ?? []
    }
    /// 连上过的主机，最近的在前。
    public static var recents: [KnownHost] {
        all.filter { $0.lastConnected != nil }.sorted { $0.lastConnected! > $1.lastConnected! }
    }
    public static func origin(_ address: String) -> String? { (try? Endpoint(address, code: ""))?.origin.absoluteString }
    public static func host(_ origin: String) -> KnownHost? { all.first { $0.used.contains(origin) } }
    /// 没有记录时用默认值：画质为“均衡”。
    public static func settings(for origin: String) -> HostSettings { host(origin)?.settings ?? HostSettings() }

    public static func update(_ origin: String, _ change: (inout KnownHost) -> Void) {
        var list = all
        let old = list.first { $0.used.contains(origin) }
        var next = old ?? KnownHost(origin: origin)
        change(&next)
        guard next != old else { return }
        list.removeAll { $0.used.contains(origin) }
        list.insert(next, at: 0)
        store(Array(list.prefix(40)))
    }
    /// 连上之后记下来，和同一台主机的其他地址合成一条。fingerprint 只能给核实过的。
    static func record(_ origin: String, fingerprint: String?, claimed: String? = nil, lan: [String], _ change: (inout KnownHost) -> Void) {
        var next = KnownHost(origin: origin)
        (next.fingerprint, next.lan) = (fingerprint, lan)
        change(&next)
        store(Array(KnownHost.recorded(next, claimed: claimed, in: all).prefix(40)))
    }
    /// 升级后合并一次旧记录。
    public static func merge() {
        let prints = UserDefaults.standard.dictionary(forKey: "CCRemoteViewer.hostFingerprintByOrigin") as? [String: String] ?? [:]
        let old = all, next = KnownHost.merged(old, prints: prints)
        if next.count != old.count || next.contains(where: { host in host.fingerprint != old.first { $0.origin == host.origin }?.fingerprint }) { store(next) }
    }
    public static func remove(_ origin: String) { store(all.filter { !$0.used.contains(origin) }) }
    public static func forgetPairing(_ origin: String) {
        guard let url = URL(string: origin) else { return }
        HostAPI(url).forgetPairing()
        update(origin) { $0.paired = false }
    }
    private static func store(_ list: [KnownHost]) {
        defaults.set(try? JSONEncoder().encode(list), forKey: key)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    public enum Reach: Equatable, Sendable { case online(ms: Int?), offline }

    /// 只问在不在线：不带口令和配对签名，也不碰 /api/，不会计入主机的口令错误次数。
    /// Tailscale 地址另有设备列表和专用解析，不在这里查。
    public nonisolated static func probe(_ origin: String) async -> Reach? {
        guard let url = URL(string: origin + "/favicon.ico"), !Tailnet.matches(url.host ?? "") else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = 3
        let watch = Watch(), session = URLSession(configuration: config, delegate: watch, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        guard let (_, response) = try? await session.data(from: url), response is HTTPURLResponse else { return .offline }
        return .online(ms: watch.ms)
    }
    private final class Watch: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        var ms: Int?
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
        // 延迟只算建立 TCP 连接的用时。
        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            guard let t = metrics.transactionMetrics.last, let start = t.connectStartDate, let end = t.secureConnectionStartDate ?? t.connectEndDate else { return }
            ms = max(1, Int(end.timeIntervalSince(start) * 1000))
        }
    }

    static func checkForTesting() {
        let saved = defaults, suite = "cc-hosts-check-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); defaults = saved }
        precondition(origin("192.0.2.1:7444/t/SECRET") == "http://192.0.2.1:7444", "记录里不能带口令")
        precondition(settings(for: "a").quality == .balanced && recents.isEmpty, "没选过画质时默认均衡")
        update("a") { $0.name = "甲"; $0.lastConnected = Date(timeIntervalSince1970: 1); var s = HostSettings(); s.quality = .sharp; s.displayID = "2"; $0.settings = s }
        update("b") { $0.name = "乙"; $0.lastConnected = Date(timeIntervalSince1970: 2) }
        update("c") { $0.settings = HostSettings() }
        precondition(recents.map(\.origin) == ["b", "a"], "最近连接的顺序或范围错误")
        precondition(settings(for: "a").quality == .sharp && settings(for: "a").displayID == "2" && settings(for: "b").quality == .balanced, "已选的画质没有按主机保留")
        update("a") { $0.lastConnected = Date(timeIntervalSince1970: 3) }
        precondition(settings(for: "a").quality == .sharp && recents.first?.origin == "a", "再次连接后设置丢失")
        remove("a")
        precondition(settings(for: "a").quality == .balanced && all.count == 2, "删除记录失败")
        // 一台主机多个地址
        let home = "http://192.168.1.5:7444", tail = "https://box.example.ts.net:7443", other = "http://10.0.0.9:7444"
        func known(_ origin: String, _ name: String, _ at: Double, paired: Bool = false) -> KnownHost {
            var h = KnownHost(origin: origin); (h.name, h.lastConnected, h.paired) = (name, Date(timeIntervalSince1970: at), paired); return h
        }
        let split = [known(home, "书房", 1, paired: true), known(tail, "书房", 3), known(other, "书房", 2)]
        let one = KnownHost.merged(split, prints: [home: "f", tail: "f", other: "f"])
        precondition(one.map(\.used) == [[tail, home], [other]], "旧记录合并错误，或把没核实的也合了")
        precondition(KnownHost.merged(one, prints: [:]) == one)
        store(one)
        record(home, fingerprint: "f", lan: [home]) { $0.name = "书房" }
        precondition(all.count == 2 && host(tail)?.used == [home, tail] && host(tail)?.lastConnected != nil, "换地址连上后没有合在一起")
        record(home, fingerprint: "g", lan: []) { $0.name = "别家" }
        precondition(host(home)?.name == "别家" && host(tail)?.used == [tail], "地址换了主人后没有分开")
        record(tail, fingerprint: "f", lan: [other]) { $0.name = "书房" }
        precondition(host(other)?.fingerprint == "f" && all.count == 2, "没记住时的旧记录没有合进来")
        // 旧地址换成了另一台没记住的主机：只拿走这个地址；还是原来那台就照旧合在一起
        let box = KnownHost.merged([known(home, "书房", 5, paired: true), known(tail, "书房", 4)], prints: [home: "f", tail: "f"])
        for claim in ["g", nil] {
            store(box)
            record(home, fingerprint: nil, claimed: claim, lan: []) { $0.name = "别家" }
            precondition(host(home)?.used == [home] && host(tail)?.name == "书房" && host(tail)?.used == [tail] && host(tail)?.fingerprint == "f", "没记住的新主机占走了原来那台的记录")
        }
        store(box)
        record(home, fingerprint: nil, claimed: "f", lan: []) { $0.name = "书房" }
        precondition(all.count == 1 && host(tail)?.used == [home, tail], "同一台主机忘记后再连，记录分成了两条")
        precondition([home, "http://172.16.0.1:7444", tail, "http://100.64.0.1:7444", "http://172.32.0.1", "https://10.0.0.1", "http://8.8.8.8"].map(Routes.rank) == [0, 0, 1, 1, 2, 2, 2])
        precondition(Routes.lan([home, "192.168.1.6", "http://8.8.8.8:7444", "http://10.0.0.1:7444/t/abc", tail]) == [home, "http://192.168.1.6:7444"], "只能收局域网地址")
    }
}

/// 键鼠和剪贴板选项，对所有主机通用。恢复时不会触发授权提示。
public enum InputPref: String, CaseIterable {
    case systemKeys = "CCRemoteViewer.systemKeys", gestures = "CCRemoteViewer.forwardGestures", autoCapture = "CCRemoteViewer.autoCapture"
    case clipboard = "CCRemoteViewer.clipboard", microphone = "CCRemoteViewer.microphone"
    public var value: Bool {
        get { UserDefaults.standard.object(forKey: rawValue) as? Bool ?? (self != .systemKeys && self != .microphone) }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: rawValue) }
    }
    public var title: String {
        switch self {
        case .systemKeys: return "接管系统快捷键"
        case .gestures: return "转发双指手势"
        case .autoCapture: return "鼠标移入画面自动接管"
        case .clipboard: return "同步剪贴板"
        case .microphone: return "把麦克风传给对方"
        }
    }
    public var help: String {
        switch self {
        case .systemKeys: return "需要辅助功能权限。未授权时使用窗口快捷键。"
        case .gestures: return "双指捏合、轻点两下或旋转作用于远程画面。关闭后仍可双指滚动。"
        case .autoCapture: return "关闭后需单击画面才会接管键鼠。按 ⌃⌥Esc 可释放。"
        case .clipboard: return "移入画面时把本机新复制的文本交给主机，移出时取回主机新复制的文本。密码管理器标记的内容不会同步。"
        case .microphone: return "鼠标在远程画面里时，对方能用你这边的麦克风，移出画面就停。对方要先装“CC 远程麦克风”，目前只支持 Mac。"
        }
    }
}
