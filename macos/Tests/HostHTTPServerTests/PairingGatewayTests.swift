import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import TailRemote

final class PairingGatewayTests: SettingsIsolatedTestCase {
    @MainActor
    func testDirectGatewayAcceptsTrustedProofWithoutCookieAndRejectsReplayOrRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TailRemote-pairing-gateway-\(UUID())")
        let web = root.appendingPathComponent("web")
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        try Data("<html></html>".utf8).write(to: web.appendingPathComponent("index.html"))
        defer { try? FileManager.default.removeItem(at: root) }

        let host = HostController(displays: PlatformDisplays(settingsURL: root.appendingPathComponent("settings.json")))
        var verifierCalls = 0
        let verifierLock = NSLock()
        let server = HostHTTPServer(webRoot: web, port: 0, handler: { req in await host.handle(req) },
                                    createUpload: { _, _, _, _, _, _ in throw PlatformError("unused") },
                                    downloadLookup: { _ in nil },
                                    pairingVerifier: { headers, method, path, bodyHash in
                                        verifierLock.lock(); verifierCalls += 1; verifierLock.unlock()
                                        guard let deviceID = headers["x-tailremote-device-id"],
                                              let timestamp = headers["x-tailremote-device-timestamp"],
                                              let nonce = headers["x-tailremote-device-nonce"],
                                              let signature = headers["x-tailremote-device-signature"] else { return HostHTTPServer.PairingVerification.invalid }
                                        return await MainActor.run {
                                            guard host.pairing.device(id: deviceID) != nil else { return HostHTTPServer.PairingVerification.revoked }
                                            return host.pairing.verifyDigest(deviceID: deviceID, timestamp: timestamp, nonce: nonce,
                                                                             method: method, path: path, bodyHash: bodyHash, signature: signature,
                                                                             consumeNonce: true) ? HostHTTPServer.PairingVerification.valid : HostHTTPServer.PairingVerification.invalid
                                        }
                                    })
        let task = Task { try await server.run() }
        defer { Task { await server.stop() }; task.cancel() }
        try await server.waitUntilListening()

        let directPort = try Self.freePort()
        try await server.configureDirect(DirectNetworkConfig(enabled: true, port: directPort, token: "A3K9M7"))
        try await Task.sleep(for: .milliseconds(100))

        let key = Curve25519.Signing.PrivateKey()
        let deviceID = "gw-" + UUID().uuidString
        let clientNonce = Data((0..<32).map { UInt8(31 - $0) })
        let clientPublicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let requestBody = try JSONSerialization.data(withJSONObject: [
            "deviceID": deviceID, "name": "网关测试", "publicKey": clientPublicKey,
            "commitment": PairingStore.pairingCommitment(clientPublicKey: clientPublicKey, clientNonce: clientNonce)
        ])
        let pending = await host.handle(HostRequest(method: "POST", path: "/api/pairing/request", body: requestBody,
                                                     local: false, direct: true, directToken: "A3K9M7",
                                                     clientIP: "192.168.1.8", hostHeader: "192.168.1.2:\(directPort)"))
        let pendingJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: pending.body) as? [String: Any])
        let requestID = try XCTUnwrap(pendingJSON["requestID"] as? String)
        let hostPublicKey = try XCTUnwrap(pendingJSON["hostPublicKey"] as? String)
        let hostNonce = try XCTUnwrap(Data(base64Encoded: pendingJSON["hostNonce"] as? String ?? ""))
        let reveal = await host.handle(HostRequest(method: "POST", path: "/api/pairing/\(requestID)/reveal",
                                                    body: try JSONSerialization.data(withJSONObject: ["nonce": clientNonce.base64EncodedString()]),
                                                    local: false, direct: true, directToken: "A3K9M7",
                                                    clientIP: "192.168.1.8", hostHeader: "192.168.1.2:\(directPort)"))
        XCTAssertEqual(reveal.status, 200)
        let code = PairingStore.pairingCodeV2(hostPublicKey: hostPublicKey, clientPublicKey: clientPublicKey,
                                              hostNonce: hostNonce, clientNonce: clientNonce)
        let confirmed = await host.handle(HostRequest(method: "POST", path: "/api/pairing/\(requestID)/confirm",
                                                       body: try JSONSerialization.data(withJSONObject: ["code": code]),
                                                       local: true, direct: false, directToken: nil, clientIP: nil,
                                                       hostHeader: "127.0.0.1"))
        XCTAssertEqual(confirmed.status, 200)

        let timestamp = String(Date().timeIntervalSince1970)
        let nonce = "nonce-" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let path = "/api/status"
        let body = Data()
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let message = Data("\(timestamp)\n\(nonce)\nGET\n\(path)\n\(digest)".utf8)
        let headers = [
            "X-TailRemote-Device-ID": deviceID,
            "X-TailRemote-Device-Timestamp": timestamp,
            "X-TailRemote-Device-Nonce": nonce,
            "X-TailRemote-Device-Signature": try key.signature(for: message).base64EncodedString(),
            "X-TailRemote-Body-SHA256": digest
        ]
        let trustedResponse = try await Self.requestAsync(path, port: directPort, headers: headers)
        let replayResponse = try await Self.requestAsync(path, port: directPort, headers: headers)
        let noProofResponse = try await Self.requestAsync(path, port: directPort)
        let fakeHeaders = headers.merging(["X-TailRemote-Device-Signature": "fake"], uniquingKeysWith: { $1 })
        let fakeDownload = try await Self.requestAsync("/api/files/download?token=unknown", port: directPort, headers: fakeHeaders)
        let fakeUpload = try await Self.requestAsync("/api/files/upload", method: "POST", port: directPort,
                                                    headers: fakeHeaders.merging(["Origin": "http://127.0.0.1:\(directPort)"], uniquingKeysWith: { $1 }),
                                                    body: Data("x".utf8))
        XCTAssertEqual(trustedResponse.status, 200)
        XCTAssertEqual(replayResponse.status, 401)
        XCTAssertEqual(noProofResponse.status, 401)
        XCTAssertEqual(fakeDownload.status, 401)
        XCTAssertEqual(fakeUpload.status, 401)

        let queryNonce = "query-" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let queryPath = "/api/files/download?token=known"
        let queryMessage = Data("\(timestamp)\n\(queryNonce)\nGET\n\(queryPath)\n\(digest)".utf8)
        let queryHeaders = headers.merging([
            "X-TailRemote-Device-Nonce": queryNonce,
            "X-TailRemote-Device-Signature": try key.signature(for: queryMessage).base64EncodedString()
        ], uniquingKeysWith: { $1 })
        let tamperedQuery = try await Self.requestAsync("/api/files/download?token=changed", port: directPort, headers: queryHeaders)
        XCTAssertEqual(tamperedQuery.status, 401)

        XCTAssertTrue(host.revokePairing(deviceID: deviceID))
        // Rotate the direct token to clear the deliberately accumulated auth-failure
        // window before checking the distinguishable revoked-device response.
        try await server.configureDirect(DirectNetworkConfig(enabled: true, port: directPort, token: "B7N4Q2"))
        let revokedResponse = try await Self.requestAsync(path, port: directPort, headers: headers)
        XCTAssertEqual(revokedResponse.status, 401)
        XCTAssertEqual(revokedResponse.json["code"] as? String, "pairing_revoked")

        let tampered = headers
        let alteredBody = Data("{}".utf8)
        let altered = try await Self.requestAsync("/api/pairing/request", method: "POST", port: directPort,
                                                  headers: tampered.merging(["Origin": "http://127.0.0.1:\(directPort)"], uniquingKeysWith: { $1 }),
                                                  body: alteredBody)
        XCTAssertTrue([401, 429].contains(altered.status))
        for _ in 0..<5 {
            _ = try await Self.requestAsync(path, port: directPort,
                                            headers: fakeHeaders.merging(["X-TailRemote-Device-Nonce": UUID().uuidString], uniquingKeysWith: { $1 }))
        }
        verifierLock.lock(); let callsBeforeLimit = verifierCalls; verifierLock.unlock()
        let limited = try await Self.requestAsync(path, port: directPort,
                                                  headers: fakeHeaders.merging(["X-TailRemote-Device-Nonce": UUID().uuidString], uniquingKeysWith: { $1 }))
        verifierLock.lock(); let callsAfterLimit = verifierCalls; verifierLock.unlock()
        XCTAssertEqual(limited.status, 429)
        XCTAssertEqual(callsAfterLimit, callsBeforeLimit, "限速 IP 仍调用了 pairingVerifier")
    }

    private static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketFailure("socket") }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }}
        guard result == 0, Darwin.listen(fd, 1) == 0 else { throw SocketFailure("bind") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &length)
        }}
        return UInt16(bigEndian: address.sin_port)
    }

    private static func request(_ path: String, method: String = "GET", port: UInt16,
                                headers: [String: String] = [:], body: Data = Data()) throws -> WireResponse {
        let client = try TCPClient(port: port)
        var fields = headers
        fields["Host"] = "127.0.0.1:\(port)"
        fields["Connection"] = "close"
        fields["Content-Length"] = String(body.count)
        try client.write("\(method) \(path) HTTP/1.1\r\n" + fields.map { "\($0.key): \($0.value)\r\n" }.joined() + "\r\n")
        try client.write(body)
        return try client.response()
    }

    private static func requestAsync(_ path: String, method: String = "GET", port: UInt16,
                                     headers: [String: String] = [:], body: Data = Data()) async throws -> WireResponse {
        try await Task.detached { try request(path, method: method, port: port, headers: headers, body: body) }.value
    }
}

