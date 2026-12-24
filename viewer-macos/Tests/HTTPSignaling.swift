import Foundation
import CFNetwork
import CryptoKit
import Network

// 仅绑定 IPv4 回环地址。每次响应后关闭连接，检查 Cookie 能否跨连接复用。
private final class MockHost {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "viewer.http.test")
    private var requests = [String]()
    private let statusDenial: String?
    var calls: [String] { queue.sync { requests } }
    var origin: String { "http://127.0.0.1:\(listener.port!.rawValue)" }

    init(statusDenial: String? = nil) throws {
        self.statusDenial = statusDenial
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        let started = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: started.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(connection, CFHTTPMessageCreateEmpty(nil, true).takeRetainedValue())
        }
        listener.start(queue: queue)
        guard started.wait(timeout: .now() + 5) == .success, listener.port != nil else {
            listener.cancel()
            throw ViewerError("回环 HTTP 服务启动失败")
        }
    }

    deinit { listener.cancel() }

    private func receive(_ connection: NWConnection, _ message: CFHTTPMessage) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, done, error in
            guard let data, error == nil else { connection.cancel(); return }
            let parsed = data.withUnsafeBytes { CFHTTPMessageAppendBytes(message, $0.bindMemory(to: UInt8.self).baseAddress!, data.count) }
            precondition(parsed, "HTTP 请求格式错误")
            func header(_ name: String) -> String? {
                CFHTTPMessageCopyHeaderFieldValue(message, name as CFString)?.takeRetainedValue() as String?
            }
            let body = CFHTTPMessageCopyBody(message)?.takeRetainedValue() as Data? ?? Data()
            guard CFHTTPMessageIsHeaderComplete(message), body.count >= Int(header("Content-Length") ?? "0")! else {
                precondition(!done, "HTTP 请求不完整")
                return self.receive(connection, message)
            }
            let method = CFHTTPMessageCopyRequestMethod(message)!.takeRetainedValue() as String
            let url = CFHTTPMessageCopyRequestURL(message)!.takeRetainedValue() as URL
            precondition(header("Origin") == self.origin && url.query == nil, "Origin 或请求地址错误")
            if method == "POST" { precondition(header("Content-Type") == "application/json") }
            else { precondition(body.isEmpty) }
            let reply = self.reply("\(method) \(url.path)", cookie: header("Cookie"), body: body)
            connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func reply(_ route: String, cookie: String?, body: Data) -> String {
        requests.append(route)
        func response(_ json: String, status: String = "200 OK", extra: String = "") -> String {
            "HTTP/1.1 \(status)\r\n\(extra)Content-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
        }
        let session = "tr_direct=mock-session"
        switch route {
        case "POST /api/auth":
            precondition(cookie == nil)
            let auth = try! JSONDecoder().decode([String: String].self, from: body)
            precondition(auth.count == 1)
            switch auth["token"] {
            case "bad-code": return response("{}", status: "401 Unauthorized")
            case "redirect": return response("{}", status: "307 Temporary Redirect", extra: "Location: \(origin)/unexpected\r\n")
            case "test-code", "ABC-234": return response(#"{"ok":true}"#, extra: "Set-Cookie: \(session); HttpOnly; SameSite=Lax; Path=/\r\n")
            default: preconditionFailure("口令字段错误")
            }
        case "GET /api/status":
            if cookie == nil { return response("{}", status: "401 Unauthorized") }
            precondition(cookie == session)
            if let statusDenial {
                return response(statusDenial, status: "401 Unauthorized")
            }
            return response(#"{"platform":"darwin","displays":[{"id":"d1","name":"Mock","pixelWidth":3840,"pixelHeight":2160}],"inputFeatures":["wheel-phase","rotate","smart-zoom","gesture-binary"]}"#)
        case "POST /api/offer":
            precondition(cookie == session)
            let offer = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
            precondition(offer["displayID"] as? String == "d1" && offer["sdp"] as? String == "mock-offer")
            precondition(offer["maxWidth"] as? Int == 2560 && offer["maxHeight"] as? Int == 1440)
            precondition(offer["token"] == nil && offer["fps"] as? Int == 60)
            return response(#"{"sessionID":"mock_1-A","sdp":"mock-answer"}"#)
        case "DELETE /api/sessions/mock_1-A":
            precondition(cookie == session)
            return response("{}")
        default: preconditionFailure("意外请求或跟随了重定向：\(route)")
        }
    }
}

/// 只回配对相关的请求，验证用口令登录后自动记住。
private final class PairingHost: URLProtocol {
    static let tailnet = "cc-pairing-check.example.ts.net"
    nonisolated(unsafe) static var denial: String?, unknown: String? // 主机不认签名时的回应；unknown 只拒这一个设备编号
    nonisolated(unsafe) static var reply = "", calls: [String] = [], hang = false, listed = false
    nonisolated(unsafe) static var key = Curve25519.Signing.PrivateKey(), reveal: [String: Any] = [:], device = "", signed = false
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix("pairing.invalid") == true || request.url?.host == tailnet }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let path = request.url!.path, raw = Self.key.publicKey.rawRepresentation
        let print = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { body.append(contentsOf: buffer[..<n]) }
        }
        let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        Self.calls.append(path)
        var out: [String: Any] = [:]
        let proof = request.value(forHTTPHeaderField: "X-TailRemote-Device-Signature") != nil
        if let denial = Self.denial, proof, path != "/api/auth", Self.unknown == nil || Self.unknown == request.value(forHTTPHeaderField: "X-TailRemote-Device-ID") {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(denial.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        switch path {
        case "/api/auth": out = ["ok": true]
        case "/api/status":
            out = ["platform": "darwin", "displays": [["id": "d1", "name": "Mock", "pixelWidth": 1920, "pixelHeight": 1080]],
                   "pairingSupported": true, "pairingByPasscode": true, "pairingByAccount": true, "pairingHostFingerprint": print]
        case "/api/pairing/request":
            Self.device = json["deviceID"] as! String
            out = ["requestID": "r1", "hostPublicKey": raw.base64EncodedString(), "hostFingerprint": print, "hostNonce": Data(count: 32).base64EncodedString()]
        case "/api/pairing/r1/reveal":
            Self.reveal = json
            if Self.hang { return }
            out = try! JSONSerialization.jsonObject(with: Data(Self.reply.utf8)) as! [String: Any]
        case "/api/pairing":
            out = ["hostPublicKey": raw.base64EncodedString(), "hostFingerprint": print, "devices": Self.listed ? [["id": Self.device]] : []]
        default: Self.signed = request.value(forHTTPHeaderField: "X-TailRemote-Device-Signature") != nil
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: out))
        client?.urlProtocolDidFinishLoading(self)
    }

    static func check() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PairingHost.self]
        func run(_ answer: String, hang: Bool = false, listed: Bool = false) async throws -> (HostAPI, String?) {
            (reply, calls, Self.hang, Self.listed, key) = (answer, [], hang, listed, Curve25519.Signing.PrivateKey())
            let api = HostAPI(URL(string: "http://pairing.invalid:7444")!, configuration: config)
            _ = try await api.load("ABC234")
            return (api, await api.remember(passcode: "ABC234", deviceName: "测试"))
        }
        let (good, none) = try await run(#"{"revealed":true,"trusted":true}"#)
        precondition(good.isTrusted && none == nil && calls == ["/api/auth", "/api/status", "/api/pairing/request", "/api/pairing/r1/reveal"])
        precondition(reveal["passcode"] as? String == "ABC234" && abs((reveal["timestamp"] as! Double) - Date().timeIntervalSince1970) < 5 && reveal["nonce"] != nil)
        _ = try await good.request("api/x")
        precondition(signed, "记住后没有改用签名")
        good.forgetPairing()
        let (late, why) = try await run(#"{"revealed":true,"trusted":false,"reason":"clock"}"#)
        precondition(!late.isTrusted && why?.contains("时间") == true)
        _ = try await late.request("api/x")
        precondition(!signed, "没记住却带了签名")
        let (busy, quiet) = try await run(#"{"revealed":true,"trusted":false,"reason":"device"}"#)
        precondition(!busy.isTrusted && quiet == nil)
        let start = Date()
        let (lost, _) = try await run("", hang: true, listed: true)
        precondition(lost.isTrusted && Date().timeIntervalSince(start) < 3.5, "应答丢失后没有查到结果，或等太久")
        lost.forgetPairing()
        let (dead, _) = try await run("", hang: true)
        precondition(!dead.isTrusted)
        // 主机移除了这台 Mac，再从别的地址连：输一次口令就够，Tailscale 不用口令也能连上。
        let yes = #"{"revealed":true,"trusted":true}"#, revoked = #"{"code":"pairing_revoked"}"#
        func at(_ address: String) -> HostAPI { HostAPI(URL(string: address)!, configuration: config) }
        defer { denial = nil }
        _ = try await run(yes)
        denial = revoked
        let moved = at("http://new.pairing.invalid:7444")
        _ = try await moved.load("ABC234")
        precondition(!moved.isTrusted, "已被移除的旧记录仍当作可信")
        denial = nil
        _ = await moved.remember(passcode: "ABC234", deviceName: "测试")
        precondition(moved.isTrusted, "换地址后没有重新记住")
        let back = at("http://new.pairing.invalid:7444")
        _ = try await back.load("")
        precondition(back.isTrusted, "重新记住后没有记下新地址")
        denial = revoked
        // 连着时被移除：只被拒一次，之后的请求不再发出去。
        var told = 0
        back.onRevoked = { told += 1 }
        calls = []
        for _ in 0..<3 {
            do { _ = try await back.request("api/x"); preconditionFailure("被移除了还放行") } catch let error as ViewerError { precondition(error.code == "pairing_revoked") }
        }
        precondition(calls == ["/api/x"] && told == 1, "被移除后还在发请求")
        do {
            _ = try await at("http://new.pairing.invalid:7444").load("")
            preconditionFailure("局域网里没有口令，应当停下")
        } catch let error as ViewerError { precondition(error.code == "pairing_revoked") }
        denial = "{}"
        let unsure = at("https://\(tailnet):7443")
        _ = try await unsure.load("")
        _ = try await unsure.request("api/x")
        precondition(!unsure.isTrusted && !signed, "Tailscale 下没有改用账号身份")
        denial = nil
        let kept = at("https://\(tailnet):7443")
        _ = try await kept.load("")
        precondition(kept.isTrusted, "只是验证失败就删了记录")
        denial = revoked
        let gone = at("https://\(tailnet):7443")
        _ = try await gone.load("")
        denial = nil
        let after = at("https://\(tailnet):7443")
        _ = try await after.load("")
        precondition(!gone.isTrusted && !after.isTrusted, "已被移除的记录没有删掉")
        // 走 Tailscale、同一个账号：不用口令就记住，也不发口令。
        func viaTailnet(_ answer: String, fresh: Bool = true) async throws -> (HostAPI, String?) {
            (reply, calls, reveal) = (answer, [], [:])
            if fresh { key = Curve25519.Signing.PrivateKey() }
            let api = at("https://\(tailnet):7443")
            _ = try await api.load("")
            return (api, await api.remember(passcode: "", deviceName: "测试"))
        }
        let (mate, quiet2) = try await viaTailnet(yes)
        precondition(mate.isTrusted && quiet2 == nil && reveal["account"] as? Bool == true && reveal["passcode"] == nil && !calls.contains("/api/auth"), "同一个账号没有自动记住")
        // 自己点过“忘记”、被主机移除过的，都不能再自动记回来；输一次口令才恢复。
        mate.forgetPairing()
        let (again, _) = try await viaTailnet(yes, fresh: false)
        precondition(!again.isTrusted && !calls.contains("/api/pairing/request"), "忘记后一连又记回来了")
        let typed = at("http://new.pairing.invalid:7444")
        _ = try await typed.load("ABC234")
        _ = await typed.remember(passcode: "ABC234", deviceName: "测试")
        precondition(typed.isTrusted && !HostAPI.accountOff(typed.identity!), "重新输口令后没有恢复")
        denial = revoked
        let removed = at("https://\(tailnet):7443")
        _ = try await removed.load("")
        denial = nil
        let (still, _) = try await viaTailnet(yes, fresh: false)
        precondition(!removed.isTrusted && !still.isTrusted && !calls.contains("/api/pairing/request"), "被主机移除后一连又记回来了")
        let (guest, silent) = try await viaTailnet(#"{"revealed":true,"trusted":false,"reason":"account"}"#)
        precondition(!guest.isTrusted && silent == nil && calls.contains("/api/pairing/request"), "别的账号应当安静地照常连接")
        // 地址换成了另一台主机：输新主机的口令，原来那台的记录要留着，也不影响它自动记住。
        for known in [false, true] {
            let (a, _) = try await run(yes)
            let first = key, firstDevice = device
            key = Curve25519.Signing.PrivateKey()
            var secondDevice = ""
            if known { // 新主机以前在别的地址连过，直接用它自己的记录，不另建一条
                let b = at("http://b.pairing.invalid:7444")
                _ = try await b.load("ABC234")
                _ = await b.remember(passcode: "ABC234", deviceName: "测试")
                secondDevice = device
            }
            (denial, unknown, calls) = (revoked, firstDevice, [])
            let b = at("http://pairing.invalid:7444")
            _ = try await b.load("ABC234")
            _ = await b.remember(passcode: "ABC234", deviceName: "测试")
            precondition(b.isTrusted && b.identity != a.identity && calls.contains("/api/pairing/request") != known && (!known || device == secondDevice), "没有按新主机继续")
            precondition(HostAPI.remembers(a.identity!) && !HostAPI.accountOff(a.identity!), "地址换了主机，却删了原来那台的记录")
            (denial, unknown, key) = (nil, nil, first)
            let home = at("https://\(tailnet):7443")
            _ = try await home.load("")
            precondition(home.isTrusted && home.identity == a.identity, "原来那台换地址后不能免口令")
            home.forgetPairing(); b.forgetPairing()
        }
        // 局域网地址即使自称支持也不用账号方式。
        (calls, key) = ([], Curve25519.Signing.PrivateKey())
        let near0 = at("http://new.pairing.invalid:7444")
        _ = try await near0.load("")
        _ = await near0.remember(passcode: "", deviceName: "测试")
        precondition(!near0.isTrusted && !calls.contains("/api/pairing/request"), "局域网地址用了账号方式")
        // 自动选的地址：不是那台主机就不用，也不删已有的配对。
        let (home, _) = try await run(yes)
        let mine = home.identity!, spare = URL(string: "http://spare.pairing.invalid:7444")!
        precondition(HostAPI.remembers(mine) && !HostAPI.remembers("unknown"))
        func refused(_ api: HostAPI) async -> String? {
            do { _ = try await api.load(""); return nil } catch { return (error as? ViewerError)?.code }
        }
        let same = await refused(HostAPI(spare, expecting: mine, configuration: config))
        precondition(same == nil, "同一台主机的另一个地址用不了")
        denial = revoked
        let stranger = await refused(HostAPI(spare, expecting: mine, configuration: config))
        precondition(stranger == "pairing_revoked" && HostAPI.remembers(mine), "别的设备说不认识，就把配对删了")
        denial = nil
        let real = key
        key = Curve25519.Signing.PrivateKey()
        let other = await refused(HostAPI(spare, expecting: mine, configuration: config))
        precondition(other == "identity" && HostAPI.remembers(mine), "地址换成别的主机后仍连上去")
        key = real
        let unknown = await refused(HostAPI(spare, expecting: "unknown", configuration: config))
        precondition(unknown == "identity", "没记住的主机也自动连了")
        home.forgetPairing()
        // 选线路：局域网优先，稍慢也等一下；太慢或不通就用 Tailscale。
        let lan = "http://192.168.1.5:7444", tail = "https://\(tailnet):7443"
        func pick(_ delay: Double, _ lanUp: Bool = true, tailUp: Bool = true) async -> (String?, Double) {
            let start = Date()
            let best = await Routes.race([tail, lan]) { origin in
                if origin == lan { try? await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
                return (origin == lan ? lanUp : tailUp) ? .online(ms: nil) : .offline
            }.first?.origin
            return (best, Date().timeIntervalSince(start))
        }
        let near = await pick(0.2), slow = await pick(5), away = await pick(0.1, false), only = await pick(1, tailUp: false), none2 = await pick(0, false, tailUp: false)
        precondition(near.0 == lan && slow.0 == tail && (0.5...2).contains(slow.1) && away.0 == tail && away.1 < 0.5 && only.0 == lan && none2.0 == nil, "选线路错误")
        print("用口令登录后自动记住：成功、拒绝、应答丢失、被移除后换地址都通过；同一 Tailscale 账号自动记住，忘记或被移除后不记回；自动选地址时核对身份、不删配对，局域网优先")
    }
}

@main struct HTTPSignaling {
    static func main() async throws {
        try await PairingHost.check()
        let mixed = ["o=- 10 2 IN IP6 ::1", "c=IN IP6 2001:db8::1", "a=rtcp:9 IN IP6 ::",
            "a=candidate:1 1 udp 1 192.0.2.10 5000 typ host", "a=candidate:2 1 udp 1 2001:db8::2 5001 typ host",
            "a=candidate:3 1 udp 1 192.0.2.20 5002 typ srflx raddr 2001:db8::3 rport 5003",
            "a=remote-candidates:1 2001:db8::4 5004", "a=fingerprint:sha-256 AA:BB:CC"].joined(separator: "\r\n")
        let filtered = Receiver.ipv4SDP(mixed)
        precondition(!filtered.contains("IP6") && !filtered.contains("2001:db8") && !filtered.contains("::1"))
        precondition(filtered.contains("192.0.2.10 5000 typ host") && filtered.hasSuffix("AA:BB:CC\r\n"))
        precondition(Receiver.ipv4SDP(filtered) == filtered)
        let candidateSDP = "a=candidate:1 1 UDP 1 192.0.2.1 5000 typ host"
        precondition(Receiver.hasIPv4HostCandidate(candidateSDP))
        precondition(Receiver.hasIPv4HostCandidate(candidateSDP, matching: 0xc0000201))
        precondition(!Receiver.hasIPv4HostCandidate(candidateSDP, matching: 0xc0000202))
        for candidate in ["udp 1 2001:db8::1 5000 typ host", "tcp 1 192.0.2.1 5000 typ host", "udp 1 192.0.2.1 5000 typ srflx", "udp 1 mac.local 5000 typ host"] {
            precondition(!Receiver.hasIPv4HostCandidate("a=candidate:1 1 " + candidate))
        }
        for raw in ["ABC-234", "abc234", "ABC 234", "123456"] {
            precondition(Endpoint.nearbyCode(address: raw, code: "") == raw)
            precondition(Endpoint.nearbyCode(address: " ", code: raw) == raw)
            precondition(Endpoint.nearbyCode(address: "macpro:7444", code: raw) == nil)
            precondition(Endpoint.nearbyCode(address: raw, code: "654321") == nil)
            do {
                _ = try Endpoint(raw, code: "")
                fatalError("不能将访问口令作为主机地址")
            } catch let error as ViewerError { precondition(error.message == Endpoint.missingAddress) }
        }
        let direct = try Endpoint("studio.local:7444", code: "ABC-234")
        precondition(direct.origin.host == "studio.local" && direct.token == "ABC-234")
        for path in ["/t/ABC234", "/T/ABC234/", "/?token=ABC234", "/?token=ABC%32%33%34"] {
            let pasted = try Endpoint("http://127.0.0.1:7444" + path, code: "OLD123")
            precondition(pasted.token == "ABC234" && pasted.origin.absoluteString == "http://127.0.0.1:7444")
        }
        for path in ["/?token=", "/?token=X&token=Y", "/t/XYZ?token=ABC234"] {
            precondition((try? Endpoint("http://127.0.0.1:7444" + path, code: "OLD123")) == nil)
        }
        for address in ["", "127.0.0.1:7444", "http://127.0.0.1:7444/t/OLD123"] {
            let pasted = try Endpoint(address, code: "http://127.0.0.1:7444/t/ABC234")
            precondition(pasted.token == "ABC234" && pasted.origin.absoluteString == "http://127.0.0.1:7444")
        }
        precondition((try? Endpoint("127.0.0.1:7445", code: "http://127.0.0.1:7444/t/ABC234")) == nil)
        precondition((try? Endpoint("other.local:7444", code: "studio.local:7444/?token=ABC234")) == nil)
        let shortName = try Endpoint("macpro:7444", code: "ABC-234")
        precondition(shortName.origin.host == "macpro")
        precondition((try? Endpoint("http://[2001:db8::1]:7444", code: "")) == nil)
        print("IPv4 媒体描述及地址检查通过")
        // 更新交接期间不能改动配对记录，解冻后恢复。
        ViewerPairingFreeze.set(true)
        precondition(!ViewerPairingFreeze.whileThawed { preconditionFailure("冻结时执行了改动") })
        ViewerPairingFreeze.set(false)
        var changed = false
        precondition(ViewerPairingFreeze.whileThawed { changed = true } && changed)
        let dns = "studio.example.ts.net"
        let link = try Endpoint(dns, code: "")
        precondition(link.origin.absoluteString == "https://studio.example.ts.net:7443" && link.token.isEmpty)
        precondition((try? Endpoint("https://studio.example.ts.net:7443", code: "wrong")) == nil)
        let status = Data(#"{"BackendState":"Running","Peer":{"node":{"DNSName":"studio.example.ts.net.","TailscaleIPs":["198.18.2.1","100.65.1.8"]}}}"#.utf8)
        precondition(Tailnet.address(for: dns, status: status) == "100.65.1.8")
        precondition(Tailnet.address(for: "other.example.ts.net", status: status) == nil)
        let chosen = try MockHost()
        let nearby = try Endpoint(chosen.origin, code: Endpoint.nearbyCode(address: "ABC-234", code: "")!)
        let remote = try await HostAPI(nearby.origin).load(nearby.token)
        precondition(remote.displays.count == 1 && chosen.calls == ["POST /api/auth", "GET /api/status"])
        let mock = try MockHost()
        let endpoint = try Endpoint(mock.origin + "/t/test-code", code: "bad-code")
        let api = HostAPI(endpoint.origin)
        func rejected(_ client: HostAPI, _ code: String, _ reason: String) async throws {
            do {
                _ = try await client.load(code)
                preconditionFailure("应拒绝此请求")
            } catch let error as ViewerError { precondition(error.message.contains(reason), error.message) }
        }
        try await rejected(api, "bad-code", "口令")
        try await rejected(api, "redirect", "307")
        for (json, reason) in [("{}", "口令已通过"), (#"{"code":"pairing_invalid"}"#, "配对验证失败")] {
            let denied = try MockHost(statusDenial: json)
            let scanned = try Endpoint(denied.origin + "/T/ABC-234", code: "bad-code")
            try await rejected(HostAPI(scanned.origin), scanned.token, reason)
            precondition(denied.calls == ["POST /api/auth", "GET /api/status"])
        }
        let host = try await api.load(endpoint.token)
        precondition(host.inputFeatures == ["wheel-phase", "rotate", "smart-zoom", "gesture-binary"] && api.inputFeatures.contains("wheel-phase"))
        let display = host.displays[0]
        try await rejected(HostAPI(endpoint.origin), "", "口令")
        var offer: [String: Any] = ["displayID": display.id, "sdp": "mock-offer", "fps": 60,
                                   "audio": false, "showCursor": false, "clientId": api.clientID, "preferredCodec": "H264"]
        for (key, value) in display.limit(1) { offer[key] = value }
        let data = try await api.request("api/offer", offer)
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        precondition(answer.sdp == "mock-answer" && answer.sessionID == "mock_1-A")
        await api.retire("invalid/id")
        await api.retire(answer.sessionID)
        precondition(mock.calls == ["POST /api/auth", "POST /api/auth", "POST /api/auth", "GET /api/status",
                                    "GET /api/status", "POST /api/offer", "DELETE /api/sessions/mock_1-A"])
        print("HTTP 信令通过：口令与 401、Origin、临时 Cookie 隔离、307 拦截、offer 应答、会话 DELETE")
    }
}
