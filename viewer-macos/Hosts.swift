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

/// 连过或设置过的主机。只记地址、名称和设置，不记口令。
public struct KnownHost: Codable, Equatable {
    public struct Screen: Codable, Equatable { public let id, name: String }
    public let origin: String
    public var name = ""
    public var platform: String?
    public var lastConnected: Date? // 空表示只改过设置，还没连上过
    public var settings: HostSettings?
    public var screens: [Screen]?
    public var paired: Bool?        // 上次连接时是否已配对，只用于显示
    public var askedPairing: Bool?  // 已经提示过一次配对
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
    public static func host(_ origin: String) -> KnownHost? { all.first { $0.origin == origin } }
    /// 没有记录时用默认值：画质为“均衡”。
    public static func settings(for origin: String) -> HostSettings { host(origin)?.settings ?? HostSettings() }

    public static func update(_ origin: String, _ change: (inout KnownHost) -> Void) {
        var list = all
        let old = list.first { $0.origin == origin }
        var next = old ?? KnownHost(origin: origin)
        change(&next)
        guard next != old else { return }
        list.removeAll { $0.origin == origin }
        list.insert(next, at: 0)
        store(Array(list.prefix(40)))
    }
    public static func remove(_ origin: String) { store(all.filter { $0.origin != origin }) }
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
    }
}

/// 键鼠和剪贴板选项，对所有主机通用。恢复时不会触发授权提示。
public enum InputPref: String, CaseIterable {
    case systemKeys = "CCRemoteViewer.systemKeys", gestures = "CCRemoteViewer.forwardGestures", autoCapture = "CCRemoteViewer.autoCapture"
    case clipboard = "CCRemoteViewer.clipboard"
    public var value: Bool {
        get { UserDefaults.standard.object(forKey: rawValue) as? Bool ?? (self != .systemKeys) }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: rawValue) }
    }
    public var title: String {
        switch self {
        case .systemKeys: return "接管系统快捷键"
        case .gestures: return "转发双指手势"
        case .autoCapture: return "鼠标移入画面自动接管"
        case .clipboard: return "同步剪贴板文本"
        }
    }
    public var help: String {
        switch self {
        case .systemKeys: return "需要辅助功能权限。未授权时使用窗口快捷键。"
        case .gestures: return "双指捏合、轻点两下或旋转作用于远程画面。关闭后仍可双指滚动。"
        case .autoCapture: return "关闭后需单击画面才会接管键鼠。按 ⌃⌥Esc 可释放。"
        case .clipboard: return "移入画面时把本机新复制的文本交给主机，移出时取回主机新复制的文本。密码管理器标记的内容不会同步。"
        }
    }
}
