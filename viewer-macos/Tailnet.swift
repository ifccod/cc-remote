import Foundation

// 只为 Tailscale 自己列出的设备指定连接地址。URL、Origin、SNI 和证书校验仍使用原域名。
public enum Tailnet {
    static func matches(_ name: String) -> Bool {
        name.lowercased().hasSuffix(".ts.net") && name.utf8.count <= 253 &&
        name.range(of: "^[a-zA-Z0-9.-]+$", options: .regularExpression) != nil
    }

    private static func node(_ name: String, status: Data) -> [String: Any]? {
        guard matches(name), let root = try? JSONSerialization.jsonObject(with: status) as? [String: Any],
              root["BackendState"] as? String == "Running" else { return nil }
        let peers = root["Peer"] as? [String: [String: Any]] ?? [:]
        var nodes = Array(peers.values)
        if let me = root["Self"] as? [String: Any] { nodes.append(me) }
        return nodes.first { node in
            guard var dns = (node["DNSName"] as? String)?.lowercased() else { return false }
            if dns.hasSuffix(".") { dns.removeLast() }
            return dns == name.lowercased()
        }
    }

    static func address(for name: String, status: Data) -> String? {
        (node(name, status: status)?["TailscaleIPs"] as? [String])?.first(where: validAddress)
    }

    // 与主机 TSAccess.networkPath 同一判据：有 CurAddr 即直连，只有 Relay 时经 DERP 中继。无法判断时返回 nil。
    static func relayed(_ name: String, status: Data) -> Bool? {
        guard let node = node(name, status: status) else { return nil }
        let text = { (key: String) in (node[key] as? String)?.trimmingCharacters(in: .whitespaces) ?? "" }
        if !text("CurAddr").isEmpty { return false }
        return text("Relay").isEmpty ? nil : true
    }

    private static func validAddress(_ address: String) -> Bool {
        var v4 = in_addr()
        return inet_pton(AF_INET, address, &v4) == 1 && UInt32(bigEndian: v4.s_addr) & 0xffc00000 == 0x64400000
    }

    public static func probe(_ url: URL, addresses: [String]) -> Data? {
        guard let address = addresses.first(where: validAddress), let host = url.host,
              matches(host), url.port == 7443, url.scheme == "https" else { return nil }
        var req = URLRequest(url: url.appendingPathComponent("api/device"), timeoutInterval: 3)
        req.setValue(url.absoluteString, forHTTPHeaderField: "Origin")
        guard let (data, code, _) = try? request(req, address: address), code == 200 else { return nil }
        return data
    }

    static func status() -> Data? {
        let paths = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/Applications/Tailscale.localized/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        guard let cli = paths.first(where: FileManager.default.isExecutableFile) else { return nil }
        return try? run(cli, ["status", "--json"])
    }

    static func resolve(_ host: String) -> String? { status().flatMap { address(for: host, status: $0) } }

    static func curlArguments(_ request: URLRequest, address: String) throws -> [String] {
        guard let url = request.url, url.scheme == "https", let host = url.host, matches(host),
              let origin = request.value(forHTTPHeaderField: "Origin"), let method = request.httpMethod else {
            throw ViewerError("Tailscale 地址无效，请粘贴主机复制的 HTTPS 链接。")
        }
        // macOS 的系统 curl 支持按请求指定解析结果。禁用用户配置和代理，不跟随重定向。
        var args = ["-q", "--silent", "--noproxy", "*", "--proto", "=https", "--connect-timeout", "6", "--max-time", String(min(12, Int(request.timeoutInterval))),
                    "--max-filesize", "4194304", "--resolve", "\(host):\(url.port ?? 443):\(address)",
                    "--request", method, "--header", "Origin: \(origin)", "--include", "--write-out", "%{http_code}"]
        for (name, value) in request.allHTTPHeaderFields ?? [:]
            where name.lowercased().hasPrefix("x-tailremote-") &&
                  !value.contains("\r") && !value.contains("\n") {
            args += ["--header", "\(name): \(value)"]
        }
        if request.httpBody != nil { args += ["--header", "Content-Type: application/json", "--data-binary", "@-"] }
        return args + ["--url", url.absoluteString]
    }

    static func request(_ request: URLRequest, address: String) throws -> (Data, Int, [String: String]) {
        let args = try curlArguments(request, address: address)
        let data = try run("/usr/bin/curl", args, input: request.httpBody)
        guard data.count >= 3, let code = Int(String(decoding: data.suffix(3), as: UTF8.self)) else { throw ViewerError("Tailscale 主机响应无效。") }
        let framed = Data(data.dropLast(3))
        let separator = Data("\r\n\r\n".utf8)
        guard let range = framed.range(of: separator) else { throw ViewerError("Tailscale 主机响应无效。") }
        var headers: [String: String] = [:]
        let headerText = String(decoding: framed[..<range.lowerBound], as: UTF8.self)
        for line in headerText.split(whereSeparator: \.isNewline).dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[String(line[..<colon]).lowercased()] = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        }
        return (Data(framed[range.upperBound...]), code, headers)
    }

    private static func run(_ executable: String, _ arguments: [String], input: Data? = nil) throws -> Data {
        try Task.checkCancellation()
        let task = Process(), output = Pipe(), body = Pipe()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.environment = ["TERM": "dumb", "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        if input == nil { task.standardInput = FileHandle.nullDevice } else { task.standardInput = body }
        try task.run()
        let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + (executable == "/usr/bin/curl" ? 14 : 4), execute: timeout)
        defer { timeout.cancel() }
        if let input {
            DispatchQueue.global().async {
                try? body.fileHandleForWriting.write(contentsOf: input)
                try? body.fileHandleForWriting.close()
            }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        try Task.checkCancellation()
        guard task.terminationStatus == 0 else {
            if task.terminationStatus == 60 { throw ViewerError("Tailscale HTTPS 证书校验失败，请检查主机证书和系统时间。") }
            throw ViewerError("Tailscale 连接失败，请确认两端在线、访问规则允许连接，并检查代理分流。")
        }
        return data
    }
}
