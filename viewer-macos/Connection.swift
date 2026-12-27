import Foundation
import os
import CryptoKit
import Security
import VideoToolbox
#if !CC_TAILRTC_VIEWER
import WebRTC
#endif

struct ViewerError: LocalizedError {
    let message: String
    let code: String?
    /// 网络一时不通之类，过一会儿再试可能成功。断线后只对这类错误继续自动重连。
    let transient: Bool
    init(_ message: String, code: String? = nil, transient: Bool = false) { self.message = message; self.code = code; self.transient = transient }
    var errorDescription: String? { message }
    static let revoked = ViewerError("主机不再记得这台 Mac：可能已被移除，或这个地址换成了别的设备。确认是你要连的电脑，再输入它的口令。", code: "pairing_revoked")
}

struct Endpoint {
    let origin: URL
    let token: String

    static let missingAddress = "请只输入一个六位访问口令来查找附近设备，或粘贴完整直连链接。"

    static func nearbyCode(address: String, code: String) -> String? {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.isEmpty || password.isEmpty else { return nil }
        let value = raw.isEmpty ? password : raw
        return looksLikeCode(value) ? value : nil
    }

    // 只识别单独输入的短口令，带端口、域名或完整链接的输入仍按地址解析。
    static func looksLikeCode(_ raw: String) -> Bool {
        let compact = raw.filter { !$0.isWhitespace && $0 != "-" }
        return compact.utf8.count == 6 && compact.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    static func looksLikeLink(_ value: String) -> Bool {
        let lower = value.lowercased()
        return lower.contains("://") || ((lower.contains(".") || lower.contains(":")) &&
               (lower.contains("/t/") || lower.contains("?token=")))
    }

    init(_ text: String, code: String) throws {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicit = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.looksLikeLink(explicit) {
            // A nearby host can prefill the first field and focus the second.
            // Never send an entire URL as a password to the prefilled origin.
            let pasted = try Endpoint(explicit, code: "")
            if !raw.isEmpty {
                let selected = try Endpoint(raw, code: "")
                guard selected.origin == pasted.origin else {
                    throw ViewerError("链接和已选主机的地址不同，请将完整链接粘贴到地址栏。")
                }
            }
            guard !pasted.token.isEmpty else { throw ViewerError("链接不含口令，请将地址填入地址栏。") }
            self = pasted
            return
        }
        if Self.looksLikeCode(raw) || (raw.isEmpty && !code.isEmpty) { throw ViewerError(Self.missingAddress) }
        let bare = !raw.contains("://")
        let invalid = ViewerError("请输入主机复制的直连链接，或地址和口令。")
        guard var parts = URLComponents(string: bare ? "http://" + raw : raw),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.fragment == nil, (1...65535).contains(parts.port ?? 7444) else { throw invalid }
        guard !host.contains(":") else { throw ViewerError("当前使用 IPv4 模式，请输入 IPv4 地址或 Tailscale 域名。") }
        let tailnet = Tailnet.matches(host)
        if tailnet && (!bare && scheme != "https" || parts.port == 7444) {
            throw ViewerError("请使用 Tailscale 卡片的 HTTPS 域名链接。直连请用 IP 地址和口令。")
        }
        let path = parts.path.split(separator: "/")
        // A pasted share URL is one complete credential. A password left in
        // the other field can belong to a different host.
        if path.count == 2 && path[0].lowercased() == "t" && parts.query == nil {
            token = String(path[1])
        } else if path.isEmpty {
            let tokens = (parts.queryItems ?? []).filter { $0.name == "token" }
            if let item = tokens.first {
                guard tokens.count == 1, let value = item.value, !value.isEmpty else { throw invalid }
                token = value
            } else {
                token = explicit
            }
        } else { throw invalid }
        guard token.utf8.count <= 256 else { throw invalid }
        parts.path = ""
        parts.query = nil
        if tailnet && !token.isEmpty { throw ViewerError("Tailscale HTTPS 使用设备身份，请清空口令并粘贴完整链接。") }
        parts.scheme = tailnet ? "https" : scheme
        parts.host = host.lowercased()
        if bare && parts.port == nil { parts.port = tailnet ? 7443 : 7444 }
        if parts.port == (parts.scheme == "http" ? 80 : 443) { parts.port = nil }
        guard let url = parts.url else { throw invalid }
        origin = url
    }
}

struct Display: Decodable {
    let id, name: String
    let pixelWidth, pixelHeight: Int
    let refreshRate: Double?
    let isVirtual: Bool?
    var temporary: Bool?
    let primary: Bool?
    let modeStatus: String?
    let actualScale: Double?
    var requestedScale: Double?
    var requestedPixelWidth, requestedPixelHeight: Int?
    var requestedRefreshRate: Double?
    var matchesAppliedMode: Bool?

    // The host compares dimensions, scale and refresh rate. Older versions
    // may report only the current scale, which cannot establish a scale mismatch.
    var degradedNote: String? {
        guard modeStatus == "degraded" else { return nil }
        if matchesAppliedMode == true, temporary != true {
            return "  ⚠ 窗口适配模式与保存设置不同"
        }
        if let actualScale, let requestedScale, actualScale > 0, requestedScale > 0,
           abs(actualScale - requestedScale) > 0.001 {
            return String(format: "  ⚠ 当前 %g×，目标 %g×", actualScale, requestedScale)
        }
        if let w = requestedPixelWidth, let h = requestedPixelHeight, w > 0, h > 0,
           w != pixelWidth || h != pixelHeight {
            return "  ⚠ 目标分辨率 \(w)×\(h)"
        }
        if let refreshRate, let requestedRefreshRate, refreshRate > 0, requestedRefreshRate > 0,
           abs(refreshRate - requestedRefreshRate) >= 0.5 {
            return String(format: "  ⚠ 当前 %g Hz，目标 %g Hz", refreshRate, requestedRefreshRate)
        }
        return "  ⚠ 显示模式与配置不符"
    }

    var usable: Bool {
        !id.isEmpty && (2...65536).contains(pixelWidth) && (2...65536).contains(pixelHeight)
    }

    func limit(_ quality: Int) -> [String: Int] {
        guard quality > 0 else { return [:] }
        let budget = quality == 1 ? 2560.0 * 1440 : 1920.0 * 1080
        let scale = min(1, sqrt(budget / (Double(pixelWidth) * Double(pixelHeight))))
        return ["maxWidth": Int(Double(pixelWidth) * scale / 2) * 2,
                "maxHeight": Int(Double(pixelHeight) * scale / 2) * 2]
    }
}

struct Host: Decodable {
    let name: String?
    let platform: String
    let displays: [Display]
    let supportsTemporaryDisplay: Bool?

    var defaultDisplayIndex: Int? {
        displays.firstIndex { $0.primary == true && $0.isVirtual != true }
            ?? displays.firstIndex { $0.isVirtual != true } ?? displays.indices.first
    }

    enum Fit: String {
        case temporary = "api/displays/temporary"
        case saved = "api/displays/virtual/mode"
        case legacy = "api/displays"
    }

    var fit: Fit {
        if displays.contains(where: { $0.isVirtual == true && $0.temporary != true }) { return .saved }
        return supportsTemporaryDisplay == true ? .temporary : .legacy
    }
    let codecs: [String]?
    let sameDevice, screenRecording, accessibility: Bool?
    let pairingSupported, pairingByPasscode, pairingByAccount: Bool?
    let pairingHostFingerprint: String?
    let inputFeatures: [String]?

    struct Session: Decodable { let id, connectionState: String? }
    let sessions: [Session]?
    struct Direct: Decodable { struct Address: Decodable { let url: String? }; let enabled: Bool?; let addresses: [Address]? }
    struct Card: Decodable { let ip: String? }
    let direct: Direct?, lan: [Card]?

    /// 主机报的局域网地址。Linux 主机不报直连地址，用网卡地址加默认端口。
    var lanOrigins: [String] {
        if let direct { return direct.enabled == false ? [] : Routes.lan((direct.addresses ?? []).compactMap(\.url)) }
        return Routes.lan((lan ?? []).compactMap(\.ip))
    }

    /// 另一台设备是否正连着这台主机。主机只留一个控制端，这时自动重连会把对方挤下线。
    /// 只认 connected：应答丢失时，主机上可能留着我们自己没连成的会话。
    static func inUse(_ sessions: [Session], mine: Set<String>) -> Bool {
        sessions.contains { $0.connectionState == "connected" && !mine.contains($0.id ?? "") }
    }
}

struct Answer: Decodable { let sessionID, sdp: String }

private struct ViewerPairingRecord: Codable {
    let deviceID: String
    var hostFingerprint: String
    var hostPublicKey: String?
    var trusted: Bool
    let privateKey: String
}

/// 更新时主程序要把配对密钥交给新版，这段时间不接受改动，免得刚写的记录被旧快照覆盖。
public enum ViewerPairingFreeze {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var frozen = false
    /// 返回后，已开始的写入都已完成，之后的写入会被拒绝。
    public static func set(_ value: Bool) { lock.withLock { frozen = value } }
    static func whileThawed(_ body: () -> Void) -> Bool {
        lock.withLock {
            if !frozen { body() }
            return !frozen
        }
    }
}

private enum ViewerPairingKeychain {
    private static let service = "com.ifccod.lanremote.viewer-pairing"

    static func load(hostFingerprint: String) -> ViewerPairingRecord? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: hostFingerprint,
                                    kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(ViewerPairingRecord.self, from: data)
    }

    static func save(_ record: ViewerPairingRecord) throws {
        guard ViewerPairingFreeze.whileThawed({ write(record) }) else {
            throw ViewerError("CC 远程正在更新，请在重新启动后再配对。")
        }
    }

    private static func write(_ record: ViewerPairingRecord) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: record.hostFingerprint,
                                    kSecAttrSynchronizable as String: kCFBooleanFalse as Any]
        if SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            _ = SecItemAdd(item as CFDictionary, nil)
        }
    }

    static func remove(hostFingerprint: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: hostFingerprint,
                                    kSecAttrSynchronizable as String: kCFBooleanFalse as Any]
        SecItemDelete(query as CFDictionary)
    }

    static func create(hostFingerprint: String) -> ViewerPairingRecord {
        let key = Curve25519.Signing.PrivateKey()
        return ViewerPairingRecord(deviceID: UUID().uuidString, hostFingerprint: hostFingerprint, hostPublicKey: nil, trusted: false, privateKey: key.rawRepresentation.base64EncodedString())
    }

    static func pairingCommitment(clientPublicKey: String, clientNonce: Data) -> String {
        let input = Data("cc-pair-commit-v1\n".utf8) + Data(clientPublicKey.utf8) + clientNonce
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    static func pairingCodeV2(hostPublicKey: String, clientPublicKey: String,
                              hostNonce: Data, clientNonce: Data) -> String {
        let input = Data("cc-pair-sas-v2\n".utf8) + Data(hostPublicKey.utf8) +
            Data(clientPublicKey.utf8) + hostNonce + clientNonce
        let digest = SHA256.hash(data: input)
        let value = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } % 1_000_000
        return String(format: "%06u", value)
    }

    static func fingerprint(_ key: Data) -> String {
        SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
    }

    static func signedHeaders(_ record: ViewerPairingRecord, method: String, path: String, body: Data) -> [String: String]? {
        guard record.trusted, let raw = Data(base64Encoded: record.privateKey), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else { return nil }
        let timestamp = String(Date().timeIntervalSince1970)
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let message = Data("\(timestamp)\n\(nonce)\n\(method.uppercased())\n\(path)\n\(digest)".utf8)
        guard let signature = try? key.signature(for: message) else { return nil }
        return ["X-TailRemote-Device-ID": record.deviceID, "X-TailRemote-Device-Timestamp": timestamp,
                "X-TailRemote-Device-Nonce": nonce, "X-TailRemote-Device-Signature": signature.base64EncodedString(),
                "X-TailRemote-Body-SHA256": digest]
    }
}

// 每次连接使用独立的临时 Cookie 容器。禁止跟随重定向，口令只发给用户指定的主机。
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// 不要引导用户直接输口令：若是有人冒充主机，口令会落到对方手里。
let hostIdentityChanged = "主机身份与配对时不一致，可能是主机重装了 CC 远程，也可能有设备在冒充它。请先到主机上确认设备列表或重新配对。"

final class HostAPI {
    let origin: URL
    private var tailnetAddress: String?
    private var isTailnet: Bool { origin.scheme == "https" && Tailnet.matches(origin.host ?? "") }
    private let session: URLSession
    let clientID = UUID().uuidString
    private var pairing: ViewerPairingRecord?
    private var pairingLoaded = false
    private var hostFingerprint: String?
    private var pendingClientNonce: Data?
    private var passcodeAccepted = false
    private var distrusted = false // 主机不认本机的记录，这次连接不用它
    private var revokedDevice: String? // 主机说已移除的设备编号
    var onRevoked: (() -> Void)? // 在发请求的线程里调用
    /// 用口令登录就会被主机记住，不用另外配对。
    private(set) var remembers = false
    private var byAccount = false // 走 Tailscale，主机可以按账号记住本机，不用口令
    private(set) var inputFeatures: Set<String> = []
    let expected: String? // 自动选的地址必须是这台主机，而且只用已存的配对登录，不发口令
    var identity: String? { hostFingerprint }
    /// 被主机移除过，或用户自己点过“忘记”的主机，不再按 Tailscale 账号自动记住，否则一连又记回来。
    /// 重新输口令或在主机上允许后清掉。
    private static let accountOffKey = "CCRemoteViewer.accountPairingOff"
    static func accountOff(_ fingerprint: String) -> Bool { UserDefaults.standard.stringArray(forKey: accountOffKey)?.contains(fingerprint) == true }
    private static func setAccountOff(_ fingerprint: String, _ off: Bool) {
        guard accountOff(fingerprint) != off else { return }
        let rest = (UserDefaults.standard.stringArray(forKey: accountOffKey) ?? []).filter { $0 != fingerprint }
        UserDefaults.standard.set(off ? rest + [fingerprint] : rest, forKey: accountOffKey)
    }
    static func remembers(_ fingerprint: String) -> Bool { ViewerPairingKeychain.load(hostFingerprint: fingerprint)?.trusted == true }

    init(_ origin: URL, expecting fingerprint: String? = nil, configuration: URLSessionConfiguration = .ephemeral) {
        self.origin = origin
        expected = fingerprint
        session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        if let fingerprint {
            hostFingerprint = fingerprint
            pairing = ViewerPairingKeychain.load(hostFingerprint: fingerprint)
            return
        }
        let mappings = UserDefaults.standard.dictionary(forKey: "CCRemoteViewer.hostFingerprintByOrigin") as? [String: String]
        hostFingerprint = mappings?[origin.absoluteString]
        if let hostFingerprint { pairing = ViewerPairingKeychain.load(hostFingerprint: hostFingerprint) }
    }
    deinit { session.finishTasksAndInvalidate() }

    @discardableResult
    func requestWithResponse(_ path: String, _ body: [String: Any]? = nil, delete: Bool = false,
                             extraHeaders: [String: String] = [:], timeout: TimeInterval = 12) async throws -> (data: Data, headers: [String: String], requestNonce: String?) {
        let requestURL: URL
        if path.contains("?") {
            guard let url = URL(string: origin.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + path) else {
                throw ViewerError("主机请求地址无效。")
            }
            requestURL = url
        } else {
            requestURL = origin.appendingPathComponent(path)
        }
        var req = URLRequest(url: requestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = delete ? "DELETE" : body == nil ? "GET" : "POST"
        req.setValue(origin.absoluteString, forHTTPHeaderField: "Origin")
        if !pairingLoaded { pairingLoaded = true }
        let bodyData: Data?
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            bodyData = try JSONSerialization.data(withJSONObject: body)
            req.httpBody = bodyData
        } else {
            bodyData = nil
        }
        // 已被移除就不再带这条记录去问：每次被拒都算一次失败，几次就会被主机限流，重新输口令也连不上。
        let signer = pairing?.deviceID
        if let signer, signer == revokedDevice { throw ViewerError.revoked }
        if let pairing, let headers = ViewerPairingKeychain.signedHeaders(pairing, method: req.httpMethod ?? "GET", path: "/" + path, body: bodyData ?? Data()) {
            for (name, value) in headers { req.setValue(value, forHTTPHeaderField: name) }
        }
        let requestNonce = req.value(forHTTPHeaderField: "X-TailRemote-Device-Nonce")
        for (name, value) in extraHeaders { req.setValue(value, forHTTPHeaderField: name) }
        let data: Data, status: Int, responseHeaders: [String: String]
        if let tailnetAddress {
            let request = req
            let result: (Data, Int, [String: String]) = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, Int, [String: String]), Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try Tailnet.request(request, address: tailnetAddress) })
                }
            }
            data = result.0
            status = result.1
            responseHeaders = result.2
        } else {
            do {
                let (bytes, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else { throw ViewerError("主机响应无效。") }
                (data, status) = (bytes, http.statusCode)
                responseHeaders = Dictionary(uniqueKeysWithValues: http.allHeaderFields.compactMap { key, value in
                    guard let key = key as? String else { return nil }
                    return (key.lowercased(), String(describing: value))
                })
            } catch is URLError {
                throw ViewerError(isTailnet ? "无法访问 Tailscale 域名。请检查两端登录、MagicDNS 和代理的 .ts.net 分流。" : "无法连接主机，请检查地址、端口和网络。", transient: true)
            }
        }
        switch status {
        case 200..<300: return (data, responseHeaders, requestNonce)
        case 401:
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? String
            if code == "pairing_revoked" {
                revokedDevice = signer
                onRevoked?()
                throw ViewerError.revoked
            }
            if code == "pairing_invalid" || (path != "api/auth" && requestNonce != nil) {
                throw ViewerError("设备配对验证失败。请检查两台电脑的时间和主机的「已记住的设备」。", code: "pairing_invalid")
            }
            if path == "api/auth" {
                throw ViewerError("口令不对。口令在对方电脑的 CC 远程主窗口里，是 6 位的“访问口令”，不是核对用的数字。", code: "passcode_rejected")
            }
            if isTailnet {
                throw ViewerError("Tailscale 身份验证失败，请检查登录状态和设备访问权限。", code: "session_required")
            }
            let message = passcodeAccepted
                ? "口令已通过，但主机会话失效。请重新连接这台主机。"
                : "此地址需要验证。请粘贴含口令的完整局域网链接，或填写主机的访问口令。"
            throw ViewerError(message, code: "session_required")
        case 403: throw ViewerError(isTailnet ? "主机拒绝了 Tailscale 请求，请检查分享地址和设备访问规则。" : "主机拒绝连接，请检查地址和访问权限。")
        case 409:
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? String
            if code == "reverse-control" { throw ViewerError("这台主机正在控制本机，不能再反过来控制它，否则画面会无限嵌套。请先在对方断开。", code: code) }
            throw ViewerError("主机当前无法建立此会话，请检查已有连接。", transient: true)
        case 503:
            if (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? String == "pairing_unavailable" {
                throw ViewerError("主机配对身份暂不可用，请在主机菜单栏「已记住的设备」中重新读取钥匙串。", code: "pairing_unavailable")
            }
            throw ViewerError("主机暂时不可用，请稍后重试。", transient: true)
        case 429: throw ViewerError("尝试次数过多，请稍后再试。")
        default: throw ViewerError("主机请求失败（HTTP \(status)）。")
        }
    }

    @discardableResult
    func request(_ path: String, _ body: [String: Any]? = nil, delete: Bool = false,
                 extraHeaders: [String: String] = [:], timeout: TimeInterval = 12) async throws -> Data {
        try await requestWithResponse(path, body, delete: delete, extraHeaders: extraHeaders, timeout: timeout).data
    }

    func load(_ token: String) async throws -> Host {
        precondition(expected == nil || token.isEmpty, "自动选的地址不能发口令")
        if isTailnet, let host = origin.host {
            guard token.isEmpty else { throw ViewerError("Tailscale HTTPS 无需口令。") }
            tailnetAddress = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: Tailnet.resolve(host)) }
            }
            try Task.checkCancellation()
        }
        if !token.isEmpty {
            passcodeAccepted = false
            try await request("api/auth", ["token": token])
            passcodeAccepted = true
        }
        var signer = pairing?.trusted == true ? pairing?.deviceID : nil
        var host = try JSONDecoder().decode(Host.self, from: try await status(hasPassword: !token.isEmpty))
        if let expected, host.pairingHostFingerprint != expected || pairing?.trusted != true { throw ViewerError(hostIdentityChanged, code: "identity") }
        inputFeatures = Set(host.inputFeatures ?? [])
        remembers = !token.isEmpty && host.pairingSupported == true && host.pairingByPasscode == true
        if let fingerprint = host.pairingHostFingerprint {
            if let previous = hostFingerprint, previous != fingerprint, pairing?.trusted == true, token.isEmpty {
                throw ViewerError(hostIdentityChanged)
            }
            hostFingerprint = fingerprint
            if !distrusted { pairing = ViewerPairingKeychain.load(hostFingerprint: fingerprint) }
            // 按指纹找到的旧记录还没给主机看过，可能早已被移除：带上签名再问一次。
            if pairing?.trusted == true, pairing?.deviceID != signer {
                signer = pairing?.deviceID
                host = try JSONDecoder().decode(Host.self, from: try await status(hasPassword: !token.isEmpty))
                guard host.pairingHostFingerprint == fingerprint else { throw ViewerError(hostIdentityChanged) }
            }
            var mappings = UserDefaults.standard.dictionary(forKey: "CCRemoteViewer.hostFingerprintByOrigin") as? [String: String] ?? [:]
            mappings[origin.absoluteString] = fingerprint
            UserDefaults.standard.set(mappings, forKey: "CCRemoteViewer.hostFingerprintByOrigin")
            byAccount = isTailnet && host.pairingSupported == true && host.pairingByAccount == true && !distrusted && !Self.accountOff(fingerprint)
        }
        guard host.sameDevice != true else { throw ViewerError("请在另一台 Mac 上连接这台主机。") }
        guard host.screenRecording != false else { throw ViewerError("请先在主机授权屏幕录制。") }
        guard !host.displays.isEmpty, host.displays.allSatisfy(\.usable) else {
            throw ViewerError("主机没有可用显示器。")
        }
        return host
    }

    /// 主机不认本机的记录时，用这次的口令或 Tailscale 身份继续。局域网里没给口令的不重试，停下来让用户输。
    private func status(hasPassword: Bool) async throws -> Data {
        do {
            return try await request("api/status")
        } catch let error as ViewerError where expected == nil && (error.code == "pairing_revoked" && (hasPassword || isTailnet) || error.code == "pairing_invalid" && isTailnet) {
            let old = pairing?.hostFingerprint
            pairing = nil
            let data = try await request("api/status")
            // 地址可能已换成另一台主机，它当然不认识这条记录：留着给原来那台用。
            guard let old, try JSONDecoder().decode(Host.self, from: data).pairingHostFingerprint == old else { return data }
            // 没说清是移除了还是时间不对的，只是这次不用，不删记录。
            if error.code == "pairing_revoked" { forgetPairing() } else { distrusted = true }
            return data
        }
    }

    /// 刚用口令登录的，或走 Tailscale 而且是同一个账号的，让主机记住本机，以后不用口令。要在 offer 之前，offer 才会核对主机签名。
    /// 最多 3 秒，没记住也照常连接；返回值是需要告诉用户的原因。口令只发给这次登录的地址，用完即丢。
    func remember(passcode: String, deviceName: String) async -> String? {
        guard !isTrusted, passcode.isEmpty ? byAccount : remembers else { return nil }
        let proof: [String: Any] = passcode.isEmpty ? ["account": true] : ["passcode": passcode]
        pairing = nil // 每次用新的设备编号和密钥
        defer { if !isTrusted { pairing = nil } }
        let asked = Task { try await requestPairing(deviceName: deviceName, proof: proof)["reason"] as? String }
        switch await Self.within(2, asked) {
        case .some("clock"): return "主机没有记住这台 Mac：两边的时间相差太多，请校准时间。这次可以照常使用。"
        case .some("storage"): return "主机没能保存这台 Mac\(passcode.isEmpty ? "，这次可以照常使用" : "，下次连接还要输口令")。请在主机上检查钥匙串授权。"
        case .some: return nil
        case nil: break
        }
        // 应答没等到，问一下结果；已记住时 pairingStatus 会存下来。
        if !isTrusted, pairing?.hostPublicKey != nil { _ = await Self.within(1, Task { _ = try await pairingStatus() }) }
        return nil
    }

    private static func within<T: Sendable>(_ seconds: Double, _ work: Task<T, Error>) async -> T? {
        // Tailscale 的请求由 curl 执行，取消不了，所以到时间就不再等它。
        defer { work.cancel() }
        let first = AsyncStream<T?> { out in
            Task { out.yield(try? await work.value); out.finish() }
            Task { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)); out.yield(nil); out.finish() }
        }
        for await value in first { return value }
        return nil
    }

    /// Creates a controller identity and asks the host for a local confirmation.
    /// proof 带口令或 Tailscale 账号时，由主机直接决定是否记住，不出核对码。
    func requestPairing(deviceName: String, proof: [String: Any]? = nil) async throws -> [String: Any] {
        if pairing == nil { pairing = ViewerPairingKeychain.create(hostFingerprint: hostFingerprint ?? "pending") }
        guard let pairing, let raw = Data(base64Encoded: pairing.privateKey), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else { throw ViewerError("无法创建配对身份。") }
        let clientPublicKey = key.publicKey.rawRepresentation.base64EncodedString()
        var clientNonce = Data(count: 32)
        let nonceLength = clientNonce.count
        clientNonce.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, nonceLength, $0.baseAddress!) }
        pendingClientNonce = clientNonce
        let commitment = ViewerPairingKeychain.pairingCommitment(clientPublicKey: clientPublicKey, clientNonce: clientNonce)
        let data = try await request("api/pairing/request", ["deviceID": pairing.deviceID, "name": String(deviceName.prefix(80)), "publicKey": clientPublicKey, "commitment": commitment])
        try Task.checkCancellation() // 已经不等了，迟到的应答不能再改动这次连接
        guard var result = try JSONSerialization.jsonObject(with: data) as? [String: Any], let fingerprint = result["hostFingerprint"] as? String, !fingerprint.isEmpty else { throw ViewerError("主机配对响应无效。") }
        guard let hostPublicKey = result["hostPublicKey"] as? String,
              let hostKeyData = Data(base64Encoded: hostPublicKey), hostKeyData.count == 32,
              ViewerPairingKeychain.fingerprint(hostKeyData) == fingerprint else {
            throw ViewerError(hostIdentityChanged)
        }
        guard let requestID = result["requestID"] as? String else { throw ViewerError("主机配对响应无效。") }
        let expected = hostFingerprint
        guard let hostNonceString = result["hostNonce"] as? String,
              let hostNonce = Data(base64Encoded: hostNonceString), hostNonce.count == 32,
              let clientNonce = pendingClientNonce else { throw ViewerError("主机配对响应缺少承诺参数。") }
        var updated = pairing
        updated.hostFingerprint = fingerprint
        updated.hostPublicKey = hostPublicKey
        if proof == nil { try ViewerPairingKeychain.save(updated) }
        self.pairing = updated
        self.hostFingerprint = fingerprint
        if let proof {
            guard fingerprint == expected else { throw ViewerError(hostIdentityChanged) }
            let body: [String: Any] = ["nonce": clientNonce.base64EncodedString(), "timestamp": Int(Date().timeIntervalSince1970)]
            let reply = try await request("api/pairing/\(requestID)/reveal", body.merging(proof) { $1 })
            try Task.checkCancellation()
            pendingClientNonce = nil
            let json = try JSONSerialization.jsonObject(with: reply) as? [String: Any]
            guard json?["trusted"] as? Bool == true else { return ["reason": json?["reason"] as? String ?? ""] }
            updated.trusted = true
            try ViewerPairingKeychain.save(updated)
            Self.setAccountOff(fingerprint, false)
            self.pairing = updated
            return ["reason": ""]
        }
        _ = try await request("api/pairing/\(requestID)/reveal", ["nonce": clientNonce.base64EncodedString()])
        result["trusted"] = false
        result["code"] = ViewerPairingKeychain.pairingCodeV2(hostPublicKey: hostPublicKey, clientPublicKey: clientPublicKey,
                                                              hostNonce: hostNonce, clientNonce: clientNonce)
        pendingClientNonce = nil
        return result
    }

    func pairingStatus() async throws -> [String: Any] {
        let extra: [String: String] = pairing.map { ["X-TailRemote-Pairing-Device-ID": $0.deviceID] } ?? [:]
        let data = try await request("api/pairing", extraHeaders: extra)
        try Task.checkCancellation()
        guard var result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ViewerError("主机配对状态无效。") }
        guard let hostPublicKey = result["hostPublicKey"] as? String,
              let hostKeyData = Data(base64Encoded: hostPublicKey), hostKeyData.count == 32,
              let hostFingerprint = result["hostFingerprint"] as? String,
              ViewerPairingKeychain.fingerprint(hostKeyData) == hostFingerprint else {
            throw ViewerError(hostIdentityChanged)
        }
        if let pairing, let previous = pairing.hostPublicKey, previous != hostPublicKey {
            throw ViewerError(hostIdentityChanged)
        }
        if var pairing, let devices = result["devices"] as? [[String: Any]], devices.contains(where: { ($0["id"] as? String) == pairing.deviceID }) {
            pairing.trusted = true
            pairing.hostPublicKey = hostPublicKey
            pairing.hostFingerprint = hostFingerprint
            self.hostFingerprint = hostFingerprint
            try ViewerPairingKeychain.save(pairing)
            Self.setAccountOff(hostFingerprint, false)
            self.pairing = pairing
            result["trusted"] = true
        }
        return result
    }

    var hasTrustedPairing: Bool { pairing?.trusted == true }
    var isTrusted: Bool { pairing?.trusted == true }

    func verifyHostIdentity(sessionID: String, offerSDP: String, answerSDP: String, signature: String?, requestNonce: String?) throws {
        guard hasTrustedPairing else { return }
        guard let signature, let raw = pairing?.hostPublicKey.flatMap({ Data(base64Encoded: $0) }),
              let requestNonce, !requestNonce.isEmpty else {
            throw ViewerError(hostIdentityChanged, code: "identity")
        }
        try Self.verifyHostIdentitySignature(publicKey: raw, sessionID: sessionID, offerSDP: offerSDP,
                                             answerSDP: answerSDP, signature: signature, requestNonce: requestNonce)
    }

    static func verifyHostIdentitySignature(publicKey raw: Data, sessionID: String, offerSDP: String,
                                            answerSDP: String, signature: String, requestNonce: String) throws {
        guard let sig = Data(base64Encoded: signature),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
            throw ViewerError(hostIdentityChanged, code: "identity")
        }
        let fingerprints = answerSDP.split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix("a=fingerprint:") }
            .map(String.init)
        guard !fingerprints.isEmpty, Set(fingerprints).count == 1 else { throw ViewerError(hostIdentityChanged, code: "identity") }
        let offerHash = SHA256.hash(data: Data(offerSDP.utf8)).map { String(format: "%02x", $0) }.joined()
        let answerHash = SHA256.hash(data: Data(answerSDP.utf8)).map { String(format: "%02x", $0) }.joined()
        let message = Data("cc-offer-answer-v1\n\(sessionID)\n\(offerHash)\n\(answerHash)\n\(requestNonce)".utf8)
        guard key.isValidSignature(sig, for: message) else { throw ViewerError(hostIdentityChanged, code: "identity") }
    }

    func forgetPairing() {
        guard ViewerPairingFreeze.whileThawed({
            if let hostFingerprint { ViewerPairingKeychain.remove(hostFingerprint: hostFingerprint) }
        }) else { return }
        if let hostFingerprint { Self.setAccountOff(hostFingerprint, true) }
        var mappings = UserDefaults.standard.dictionary(forKey: "CCRemoteViewer.hostFingerprintByOrigin") as? [String: String] ?? [:]
        mappings.removeValue(forKey: origin.absoluteString)
        UserDefaults.standard.set(mappings, forKey: "CCRemoteViewer.hostFingerprintByOrigin")
        pairing = nil
        pairingLoaded = true
    }

    // 主机侧采集、编码帧率与 Tailscale 路径。旧主机缺字段时返回 nil 值，由 UI 显示未知。
    func hostStats(_ id: String, previous: HostStats?) async -> HostStats? {
        guard id.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil,
              let data = try? await request("api/sessions/\(id)/stats"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return HostStats(json, previous: previous)
    }

    func retire(_ id: String) async {
        guard id.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil else { return }
        _ = try? await request("api/sessions/" + id, delete: true)
    }
}

// 链路与主机各自最多一个请求。取消后即使底层请求迟到，也不能覆盖下一次采样。
@MainActor final class StatsPoll {
    private var task: Task<Void, Never>?

    func sample<Value>(_ read: @escaping @MainActor () async -> Value, apply: @escaping @MainActor (Value) -> Void) {
        guard task == nil else { return }
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await read()
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            apply(result)
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    #if LOOPBACK_TEST
    var pending: Task<Void, Never>? { task }
    #endif
}

struct HostStats {
    var captureFPS, encodedFPS: Int?
    var encodeMs: Double?
    var tailscale: String?
    private let at, captured, encoded, encodeSeconds: Double?

    init(_ json: [String: Any], previous: HostStats? = nil) {
        func number(_ key: String) -> Double? {
            guard let n = (json[key] as? NSNumber)?.doubleValue, n.isFinite, n >= 0 else { return nil }
            return n
        }
        at = number("sampleSeconds")
        captured = number("framesCaptured")
        encoded = number("framesEncoded")
        encodeSeconds = number("totalEncodeTime")
        if at == nil {
            // 旧主机只有会话平均值，不用控制端请求耗时估算主机速率。
            captureFPS = number("captureFPS").flatMap { Int(exactly: $0.rounded()) }
            encodedFPS = (number("encodedFPS") ?? number("framesPerSecond") ?? number("fps")).flatMap { Int(exactly: $0.rounded()) }
            encodeMs = number("avgEncodeMs")
        } else if let at, let previous, let start = previous.at, (0.1...5).contains(at - start) {
            if let captured, let old = previous.captured, captured >= old {
                captureFPS = Int(exactly: ((captured - old) / (at - start)).rounded())
            }
            if let encoded, let old = previous.encoded, encoded >= old {
                encodedFPS = Int(exactly: ((encoded - old) / (at - start)).rounded())
                if encoded > old, let encodeSeconds, let before = previous.encodeSeconds, encodeSeconds >= before {
                    encodeMs = (encodeSeconds - before) * 1000 / (encoded - old)
                }
            }
        }
        // TSAccess 只报告 direct 或 relay:<DERP 区域>，区域代号不含地址信息。
        switch json["networkPath"] as? String {
        case "direct": tailscale = "Tailscale 直连"
        case let path? where path.hasPrefix("relay:"): tailscale = "Tailscale DERP 中继（\(path.dropFirst(6))）"
        default: tailscale = nil
        }
    }
}

// 每秒一份链路摘要。路径只按候选类型和地址段归类，不保存、不显示真实 IP。
struct LinkStats {
    typealias Entry = (type: String, values: [String: Any])
    var path = "未知", rttMs: Int?, mbps: Double?, lossPercent: Double?, jitterMs: Double?
    private var bytes = 0.0, received = 0.0, lost = 0.0, at = 0.0

    init(_ entries: [String: Entry], at: TimeInterval, previous: LinkStats?) {
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init) }
        let pairID = entries.values.first { $0.type == "transport" }?.values["selectedCandidatePairId"] as? String
        let pair = pairID.flatMap { entries[$0] }
            ?? entries.values.first { $0.type == "candidate-pair" && $0.values["state"] as? String == "succeeded" && $0.values["nominated"] as? Bool != false }
        if let pair {
            let local = (pair.values["localCandidateId"] as? String).flatMap { entries[$0] }
            let remote = (pair.values["remoteCandidateId"] as? String).flatMap { entries[$0] }
            path = Self.path(local: local?.values["candidateType"] as? String, remote: remote?.values["candidateType"] as? String,
                             remoteAddress: (remote?.values["address"] ?? remote?.values["ip"]) as? String)
            rttMs = num(pair.values["currentRoundTripTime"]).map { Int(($0 * 1000).rounded()) }
        }
        let video = entries.values.filter { $0.type == "inbound-rtp" && $0.values["kind"] as? String == "video" }
        // WebRTC 的 jitter 单位是秒，描述 RTP 到达间隔波动，不是播放缓冲时长。
        jitterMs = video.compactMap { num($0.values["jitter"]) }.filter { $0.isFinite && $0 >= 0 }.max().map { $0 * 1000 }
        let bytes = video.compactMap { num($0.values["bytesReceived"]) }.reduce(0, +)
        let received = video.compactMap { num($0.values["packetsReceived"]) }.reduce(0, +)
        let lost = video.compactMap { num($0.values["packetsLost"]) }.reduce(0, +)
        sample(bytes: bytes, received: received, lost: lost, at: at, previous: previous)
    }

    #if CC_TAILRTC_VIEWER
    init(path: String, rttMs: Double, jitter: Double? = nil, videoBytes: UInt64, packets: UInt64, lost: UInt64,
         at: TimeInterval, previous: LinkStats?) {
        self.path = path
        self.rttMs = rttMs > 0 ? Int(exactly: rttMs.rounded()) : nil
        jitterMs = jitter.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        sample(bytes: Double(videoBytes), received: Double(packets), lost: Double(lost), at: at, previous: previous)
    }
    #endif

    private mutating func sample(bytes: Double, received: Double, lost: Double, at: TimeInterval, previous: LinkStats?) {
        self.bytes = bytes
        self.received = received
        self.lost = lost
        self.at = at
        // 需要相邻两次采样才能算速率；首次或计数回退（重连）时显示未知。
        guard let previous, at > previous.at, bytes >= previous.bytes, received >= previous.received else { return }
        mbps = (bytes - previous.bytes) * 8 / (at - previous.at) / 1_000_000
        let total = (received - previous.received) + max(0, lost - previous.lost)
        lossPercent = total > 0 ? max(0, lost - previous.lost) / total * 100 : nil
    }

    // `.ts.net` 只说明信令入口；媒体走 100.64/10 时也无法区分 Tailscale 直连还是中继。
    static func path(local: String?, remote: String?, remoteAddress: String?) -> String {
        let types = [local, remote]
        if types.contains("relay") { return "TURN 中继" }
        if types.contains("srflx") || types.contains("prflx") { return "IPv4 打洞" }
        guard types.allSatisfy({ $0 == "host" }), let remoteAddress else { return "未知" }
        let octets = remoteAddress.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { return "未知" }
        switch (octets[0], octets[1]) {
        case (127, _): return "本机回环"
        case (100, 64...127): return "Tailscale 隧道"
        case (10, _), (172, 16...31), (192, 168), (169, 254): return "局域网直连"
        default: return "IPv4 直连"
        }
    }
}

final class Receiver: NSObject {
    #if CC_TAILRTC_VIEWER
    var transport: NativeTransport?
    #else
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        // 试验开关按进程读取，默认仍使用 WebRTC 的 H.264 解码器。
        let native = ProcessInfo.processInfo.environment["CC_NATIVE_H264"] == "1"
        let factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: ReceiverVideoDecoderFactory(nativeH264: native))
        let options = RTCPeerConnectionFactoryOptions()
        options.ignoreVPNNetworkAdapter = false
        #if LOOPBACK_TEST
        options.ignoreLoopbackNetworkAdapter = false
        #endif
        factory.setOptions(options)
        return factory
    }()
    private var peer: RTCPeerConnection!
    private var input, mouse: RTCDataChannel?
    private var track: RTCVideoTrack?
    private var audioTrack: RTCAudioTrack?
    #endif
    private(set) var closed = false
    private(set) var ready = false
    private var hasFrame = false
    /// 仅基准测试传入的分阶段观测器；线上路径不创建实例，不分配数组也不打逐帧日志。
    /// 后台入队时间仅反映渲染器接收，离屏场景不能代表物理屏幕扫描上屏。
    final class CadenceTrace {
        private(set) var decodeTimestamps = [UInt64]()
        private(set) var enqueueTimestamps = [UInt64]()
        private(set) var rendererBusyDrops = 0
        private(set) var sampleFailures = 0
        private(set) var mainThreadCoalesced = 0

        init(capacity: Int = 256) {
            decodeTimestamps.reserveCapacity(capacity)
            enqueueTimestamps.reserveCapacity(capacity)
        }

        fileprivate func recordDecode(_ ns: UInt64) {
            decodeTimestamps.append(ns)
        }

        fileprivate func recordPresent(_ outcome: Desktop.EnqueueOutcome, at ns: UInt64) {
            switch outcome {
            case .enqueued: enqueueTimestamps.append(ns)
            case .rendererBusy: rendererBusyDrops += 1
            case .sampleFailed: sampleFailures += 1
            }
        }

        fileprivate func recordMainCoalesced() {
            mainThreadCoalesced += 1
        }
    }

    private var onFrame: ((CVPixelBuffer) -> Void)?
    private var present: ((CVPixelBuffer) -> Desktop.EnqueueOutcome)?
    private var trace: CadenceTrace?
    private var presentedSize = CGSize.zero
    private var observeEveryFrame = false

    @MainActor func display(on desktop: Desktop, trace: CadenceTrace? = nil, observe: ((CVPixelBuffer) -> Void)? = nil) {
        let presenter = desktop.backgroundPresenter()
        frameLock.withLock {
            present = presenter
            self.trace = trace
            observeEveryFrame = observe != nil
            presentedSize = .zero
        }
        onFrame = { [weak desktop] image in
            if presenter == nil { desktop?.show(image) } else { desktop?.updateSize(image) }
            observe?(image)
        }
    }

    func stopRendering() {
        frameLock.withLock { present = nil; trace = nil; latest = nil }
        onFrame = nil
    }
    var onReady: (() -> Void)?
    var onFailure: ((String) -> Void)?
    var onCursor: ((String) -> Void)?
    var onInputSourceUnavailable: (() -> Void)?
    var onWindowDisplay: ((String) -> Void)?
    private let frameLock = NSLock()
    private var latest: CVPixelBuffer?
    // 主线程读解码回调数时，不等渲染器的 flush 或 enqueue。
    private let frames = OSAllocatedUnfairLock(initialState: 0)

    static func hasIPv4HostCandidate(_ sdp: String, matching localIP: UInt32? = nil) -> Bool {
        for line in sdp.split(whereSeparator: \.isNewline) where line.hasPrefix("a=candidate:") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            var ip = in_addr()
            if fields.count >= 8, fields[2].lowercased() == "udp", fields[7] == "host",
               inet_pton(AF_INET, String(fields[4]), &ip) == 1, ip.s_addr != 0,
               localIP == nil || localIP == ip.s_addr.bigEndian { return true }
        }
        return false
    }

    // 保留 DTLS 指纹等非地址字段。旧主机应答可能仍含双栈候选。
    static func ipv4SDP(_ sdp: String) -> String {
        let lines = sdp.split(whereSeparator: \.isNewline).compactMap { raw -> String? in
            let line = String(raw)
            if line.hasPrefix("a=candidate:") {
                let fields = raw.split(whereSeparator: \.isWhitespace)
                var ip = in_addr()
                guard fields.count >= 8, inet_pton(AF_INET, String(fields[4]), &ip) == 1,
                      !fields.dropFirst().contains(where: { $0.contains(":") }) else { return nil }
            } else if line.hasPrefix("a=remote-candidates:") {
                return nil
            } else if line.hasPrefix("o=") || line.hasPrefix("c=") || line.hasPrefix("a=rtcp:") {
                return line.replacingOccurrences(of: #"(?i)IN\s+IP6\s+\S+"#, with: "IN IP4 0.0.0.0", options: .regularExpression)
            }
            return line
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    @MainActor func apply(_ answer: String) async throws {
        let filtered = Self.ipv4SDP(answer)
        guard filtered.contains("a=candidate:") else {
            throw ViewerError("主机没有提供可用的 IPv4 媒体地址。请检查局域网或 Tailscale 连接。")
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        try await applyFilteredAnswer(filtered)
    }

    func checkReady() {
        guard !closed, !ready, inputOpen else { return }
        guard hasFrame else { send(Data("request-keyframe".utf8), binary: false); return }
        send(Data("video-ready".utf8), binary: false)
        ready = true
        onReady?()
    }

    func close() {
        guard !closed else { return }
        closed = true
        ready = false
        closeTransport()
        onFailure = nil
        stopRendering()
        onReady = nil
        onCursor = nil
        onInputSourceUnavailable = nil
        onWindowDisplay = nil
    }

    /// 主机主动换了会话，不能自动重连去抢回来。
    static let replaced = "主机已切换会话。"
    func fail(_ message: String) { if !closed { onFailure?(message) } }
    func takeFrameCount() -> Int { frames.withLock { count in defer { count = 0 }; return count } }
    func render(_ buffer: CVPixelBuffer) {
        // 新系统直接投递到显示队列。主线程只处理首帧和尺寸变化，旧系统仍只保留最新帧。
        frames.withLock { $0 += 1 }
        let pending = frameLock.withLock { () -> Bool in
            if let trace { trace.recordDecode(DispatchTime.now().uptimeNanoseconds) }
            if let present {
                let outcome = present(buffer)
                if let trace { trace.recordPresent(outcome, at: DispatchTime.now().uptimeNanoseconds) }
                guard outcome == .enqueued else { return true }
                if !observeEveryFrame {
                    let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
                    if presentedSize == size { return true }
                    presentedSize = size
                }
            }
            let pending = latest != nil
            if pending, let trace { trace.recordMainCoalesced() }
            latest = buffer
            return pending
        }
        if pending { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed else { return }
            let image = self.frameLock.withLock { defer { self.latest = nil }; return self.latest }
            guard let image else { return }
            self.onFrame?(image)
            if !self.hasFrame { self.hasFrame = true; self.checkReady() }
        }
    }
    // 会话中静音只停用远端音轨，不重新协商，也不影响主机采集。
    var muted = false { didSet { setMuted(muted) } }

    func receiveText(_ text: String) {
        if text == "input-source-unavailable" {
            DispatchQueue.main.async { [weak self] in if self?.closed == false { self?.onInputSourceUnavailable?() } }
        } else if text == "pairing-revoked" {
            DispatchQueue.main.async { [weak self] in self?.fail(ViewerError.revoked.message) }
        } else if ["session-replaced", "direction-switched"].contains(text) {
            DispatchQueue.main.async { [weak self] in self?.fail(Self.replaced) }
        } else if let cursor = Self.event(text, "cursor-shape", "cursor") {
            DispatchQueue.main.async { [weak self] in if self?.closed == false { self?.onCursor?(cursor) } }
        } else if let id = Self.event(text, "window-display", "id") {
            DispatchQueue.main.async { [weak self] in if self?.closed == false { self?.onWindowDisplay?(id) } }
        }
    }

    // 主机每 75 ms 比对一次系统光标，只在形状变化时发送 {"type":"cursor-shape","cursor":"text"}。
    // 刚点开的应用只在另一块屏上时，主机发送 {"type":"window-display","id":"<屏幕标识>"}。
    static func event(_ text: String, _ type: String, _ key: String) -> String? {
        guard text.hasPrefix("{"), let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              json["type"] as? String == type else { return nil }
        return json[key] as? String
    }
}

#if !CC_TAILRTC_VIEWER
extension Receiver: RTCPeerConnectionDelegate, RTCDataChannelDelegate, RTCVideoRenderer {
    private var inputOpen: Bool { input?.readyState == .open }
    private func setMuted(_ muted: Bool) { audioTrack?.isEnabled = !muted }

    @MainActor func offer(codec: String, audio: Bool, lanInterfaceIP: UInt32? = nil) async throws -> String {
        try Task.checkCancellation()
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.tcpCandidatePolicy = .disabled
        config.disableIPV6OnWiFi = true
        config.maxIPv6Networks = 0
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let failed = ViewerError("无法初始化 WebRTC 接收端。")
        guard let pc = Self.factory.peerConnection(with: config, constraints: constraints, delegate: self) else { throw failed }
        peer = pc
        let recv = RTCRtpTransceiverInit()
        recv.direction = .recvOnly
        guard let video = pc.addTransceiver(of: .video, init: recv) else { throw failed }
        let caps = Self.factory.rtpReceiverCapabilities(forKind: "video").codecs
        let preferred = caps.filter { $0.name.uppercased() == codec }
        guard !preferred.isEmpty else { throw ViewerError("接收端不支持所选编码。") }
        try video.setCodecPreferences(preferred + caps.filter { !preferred.contains($0) }, error: ())
        if audio { _ = pc.addTransceiver(of: .audio, init: recv) }
        let fast = RTCDataChannelConfiguration()
        fast.isOrdered = false
        fast.maxRetransmits = 0
        input = pc.dataChannel(forLabel: "input", configuration: RTCDataChannelConfiguration())
        mouse = pc.dataChannel(forLabel: "mouse", configuration: fast)
        guard let input, mouse != nil else { throw failed }
        input.delegate = self
        let offer = try await pc.offer(for: constraints)
        try Task.checkCancellation()
        try await pc.setLocalDescription(offer)
        // 直连应答已包含主机地址。给本地网卡短暂的收集窗口，拿到 IPv4 UDP 候选即可协商。
        // 慢网卡和仅有 IPv6 的场景保留原来的 500 ms 上限。
        for attempt in 0..<50 {
            if pc.iceGatheringState == .complete { break }
            if attempt == 1, let lanInterfaceIP, let sdp = pc.localDescription?.sdp,
               Self.hasIPv4HostCandidate(sdp, matching: lanInterfaceIP) { break }
            if attempt >= 3, attempt.isMultiple(of: 3), let sdp = pc.localDescription?.sdp,
               Self.hasIPv4HostCandidate(sdp) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try Task.checkCancellation()
        guard let sdp = pc.localDescription?.sdp, sdp.contains(" \(codec)/90000") else { throw failed }
        return Self.ipv4SDP(sdp)
    }

    @MainActor private func applyFilteredAnswer(_ filtered: String) async throws {
        guard let peer else { throw ViewerError("尚未初始化接收端。") }
        try await peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: filtered))
    }

    func send(_ bytes: Data, hover: Bool = false, binary: Bool = true) {
        guard !closed, let input, input.readyState == .open else { return }
        let channel = hover && mouse?.readyState == .open ? mouse! : input
        if !channel.sendData(RTCDataBuffer(data: bytes, isBinary: binary)), !hover {
            DispatchQueue.main.async { [weak self] in self?.fail("输入通道中断。") }
        }
    }

    /// 麦克风的声音只走不重传的通道，没打开或积压时直接丢，不能占键鼠的通道。
    func sendMic(_ data: Data) {
        guard !closed, let mouse, mouse.readyState == .open, mouse.bufferedAmount < 4_096 else { return }
        mouse.sendData(RTCDataBuffer(data: data, isBinary: true))
    }

    private func closeTransport() {
        input?.delegate = nil
        track?.remove(self)
        audioTrack = nil
        track = nil
        peer?.delegate = nil
        peer?.close()
    }

    @MainActor func linkStats(previous: LinkStats?) async -> LinkStats? {
        guard !closed, let peer else { return nil }
        let report = await withCheckedContinuation { done in peer.statistics { done.resume(returning: $0) } }
        guard !closed else { return nil }
        let entries = report.statistics.mapValues { (type: $0.type, values: $0.values as [String: Any]) }
        return LinkStats(entries, at: ProcessInfo.processInfo.systemUptime, previous: previous)
    }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let buffer = (frame?.buffer as? RTCCVPixelBuffer)?.pixelBuffer else { return }
        render(buffer)
    }

    func peerConnection(_ pc: RTCPeerConnection, didAdd r: RTCRtpReceiver, streams: [RTCMediaStream]) {
        if let audio = r.track as? RTCAudioTrack {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.closed else { return }
                self.audioTrack = audio
                audio.isEnabled = !self.muted
            }
            return
        }
        guard let video = r.track as? RTCVideoTrack else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed else { return }
            self.track = video
            video.add(self)
        }
    }
    func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCPeerConnectionState) {
        if [.failed, .disconnected, .closed].contains(state) {
            DispatchQueue.main.async { [weak self] in self?.fail("连接已断开，请重新连接。") }
        }
    }
    func dataChannelDidChangeState(_ dc: RTCDataChannel) {
        DispatchQueue.main.async { [weak self] in
            if dc.readyState == .open { self?.checkReady() }
            else if dc.readyState != .connecting { self?.fail("输入通道已关闭。") }
        }
    }
    func dataChannel(_ dc: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard !buffer.isBinary, buffer.data.count < 128, let text = String(data: buffer.data, encoding: .utf8) else { return }
        receiveText(text)
    }
    func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCSignalingState) {}
    func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
    func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCIceConnectionState) {}
    func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
    func peerConnection(_ pc: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ pc: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ pc: RTCPeerConnection, didOpen channel: RTCDataChannel) {}
}
#endif
