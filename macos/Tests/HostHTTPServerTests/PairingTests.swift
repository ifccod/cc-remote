import CryptoKit
import Foundation
import XCTest
@testable import TailRemote

final class PairingTests: SettingsIsolatedTestCase {
    @MainActor
    func testHostIdentitySignatureBindsSessionAndFingerprintLine() throws {
        let host = HostController(displays: PlatformDisplays(settingsURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        let sessionID = UUID().uuidString
        let fingerprint = "a=fingerprint:sha-256 AA:BB:CC"
        let message = Data("\(sessionID)\n\(fingerprint)".utf8)
        let signatureString = try XCTUnwrap(host.pairing.signHostIdentity(message))
        let signature = try XCTUnwrap(Data(base64Encoded: signatureString))
        let keyData = try XCTUnwrap(Data(base64Encoded: host.pairing.publicKey))
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: keyData)
        XCTAssertTrue(key.isValidSignature(signature, for: message))
        XCTAssertFalse(key.isValidSignature(signature, for: Data("\(sessionID)\na=fingerprint:sha-256 CHANGED".utf8)))
    }

    @MainActor
    func testPairingConfirmationStoresKeyAndRevocationRejectsProof() async throws {
        let host = HostController(displays: PlatformDisplays(settingsURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        let key = Curve25519.Signing.PrivateKey()
        let deviceID = "test-" + UUID().uuidString
        let clientNonce = Data((0..<32).map { UInt8($0) })
        let clientPublicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let requestBody = try JSONSerialization.data(withJSONObject: [
            "deviceID": deviceID,
            "name": "测试控制端",
            "publicKey": clientPublicKey,
            "commitment": PairingStore.pairingCommitment(clientPublicKey: clientPublicKey, clientNonce: clientNonce)
        ])
        let request = HostRequest(method: "POST", path: "/api/pairing/request", body: requestBody,
                                  local: false, direct: false, directToken: nil, clientIP: "100.64.0.2", hostHeader: "host")
        let pendingResponse = await host.handle(request)
        XCTAssertEqual(pendingResponse.status, 200)
        let pending = try XCTUnwrap(try JSONSerialization.jsonObject(with: pendingResponse.body) as? [String: Any])
        let requestID = try XCTUnwrap(pending["requestID"] as? String)
        let hostPublicKey = try XCTUnwrap(pending["hostPublicKey"] as? String)
        let hostNonce = try XCTUnwrap(Data(base64Encoded: pending["hostNonce"] as? String ?? ""))
        let reveal = HostRequest(method: "POST", path: "/api/pairing/\(requestID)/reveal",
                                 body: try JSONSerialization.data(withJSONObject: ["nonce": clientNonce.base64EncodedString()]),
                                 local: false, direct: false, directToken: nil, clientIP: "100.64.0.2", hostHeader: "host")
        let revealResponse = await host.handle(reveal)
        XCTAssertEqual(revealResponse.status, 200)
        let repeatedReveal = await host.handle(reveal)
        XCTAssertEqual(repeatedReveal.status, 409)
        let code = PairingStore.pairingCodeV2(hostPublicKey: hostPublicKey, clientPublicKey: clientPublicKey,
                                              hostNonce: hostNonce, clientNonce: clientNonce)

        let confirmBody = try JSONSerialization.data(withJSONObject: ["code": code])
        let confirm = HostRequest(method: "POST", path: "/api/pairing/\(requestID)/confirm", body: confirmBody,
                                  local: true, direct: false, directToken: nil, clientIP: nil, hostHeader: "127.0.0.1")
        let confirmResponse = await host.handle(confirm)
        XCTAssertEqual(confirmResponse.status, 200)

        let timestamp = String(Date().timeIntervalSince1970)
        let nonce = "nonce-" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let digest = SHA256.hash(data: Data()).map { String(format: "%02x", $0) }.joined()
        let message = Data("\(timestamp)\n\(nonce)\nGET\n/api/status\n\(digest)".utf8)
        let signature = try key.signature(for: message).base64EncodedString()
        let proofHeaders = ["x-tailremote-device-id": deviceID, "x-tailremote-device-timestamp": timestamp,
                            "x-tailremote-device-nonce": nonce,
                            "x-tailremote-device-signature": signature]
        let status = HostRequest(method: "GET", path: "/api/status", body: Data(), local: false, direct: false,
                                 directToken: nil, clientIP: "100.64.0.2", hostHeader: "host", headers: proofHeaders)
        let trustedStatus = await host.handle(status)
        XCTAssertEqual(trustedStatus.status, 200)

        let revoke = HostRequest(method: "DELETE", path: "/api/pairing/\(deviceID)/revoke", body: Data(),
                                 local: true, direct: false, directToken: nil, clientIP: nil, hostHeader: "127.0.0.1")
        let revokeResponse = await host.handle(revoke)
        XCTAssertEqual(revokeResponse.status, 200)
        let revokedStatus = await host.handle(status)
        XCTAssertEqual(revokedStatus.status, 401)
    }

    @MainActor
    func testPairingCommitmentRevealBindsSASAndRejectsLegacyOrPrematureConfirm() async throws {
        let host = HostController(displays: PlatformDisplays(settingsURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        let key = Curve25519.Signing.PrivateKey()
        let clientPublicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let nonceA = Data((0..<32).map { UInt8($0) })
        let nonceB = Data((0..<32).map { UInt8(255 - $0) })
        let deviceID = "sas-" + UUID().uuidString
        let body = try JSONSerialization.data(withJSONObject: [
            "deviceID": deviceID, "name": "SAS", "publicKey": clientPublicKey,
            "commitment": PairingStore.pairingCommitment(clientPublicKey: clientPublicKey, clientNonce: nonceA)
        ])
        let request = HostRequest(method: "POST", path: "/api/pairing/request", body: body,
                                  local: false, direct: false, directToken: nil, clientIP: "100.64.0.2", hostHeader: "host")
        let pendingResponse = await host.handle(request)
        XCTAssertEqual(pendingResponse.status, 200)
        let pending = try XCTUnwrap(try JSONSerialization.jsonObject(with: pendingResponse.body) as? [String: Any])
        let requestID = try XCTUnwrap(pending["requestID"] as? String)
        XCTAssertNil(pending["code"])

        let premature = await host.handle(HostRequest(method: "POST", path: "/api/pairing/\(requestID)/confirm",
                                                       body: Data("{}".utf8), local: true, direct: false,
                                                       directToken: nil, clientIP: nil, hostHeader: "127.0.0.1"))
        XCTAssertEqual(premature.status, 403)
        let wrongReveal = await host.handle(HostRequest(method: "POST", path: "/api/pairing/\(requestID)/reveal",
                                                        body: try JSONSerialization.data(withJSONObject: ["nonce": nonceB.base64EncodedString()]),
                                                        local: false, direct: false, directToken: nil,
                                                        clientIP: "100.64.0.2", hostHeader: "host"))
        XCTAssertEqual(wrongReveal.status, 403)
        XCTAssertNotEqual(PairingStore.pairingCodeV2(hostPublicKey: host.pairing.publicKey,
                                                     clientPublicKey: clientPublicKey, hostNonce: Data(repeating: 1, count: 32), clientNonce: nonceA),
                          PairingStore.pairingCodeV2(hostPublicKey: host.pairing.publicKey,
                                                     clientPublicKey: clientPublicKey, hostNonce: Data(repeating: 1, count: 32), clientNonce: nonceB))

        let legacy = await host.handle(HostRequest(method: "POST", path: "/api/pairing/request", body: Data("{\"deviceID\":\"legacy-12345678\",\"name\":\"old\",\"publicKey\":\"\(clientPublicKey)\"}".utf8),
                                        local: false, direct: false, directToken: nil, clientIP: "100.64.0.2", hostHeader: "host"))
        XCTAssertEqual(legacy.status, 400)
    }

    @MainActor
    func testFutureTimestampNonceRemainsRejectedAfterSixtyOneSeconds() async throws {
        let host = HostController(displays: PlatformDisplays(settingsURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        var wall = Date(timeIntervalSince1970: 1_700_000_000)
        var uptime: UInt64 = 10_000_000_000
        host.pairing.nowProvider = { (wall, uptime) }
        let key = Curve25519.Signing.PrivateKey()
        let clientPublicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let clientNonce = Data(repeating: 7, count: 32)
        let body = try JSONSerialization.data(withJSONObject: [
            "deviceID": "clock-" + UUID().uuidString, "name": "Clock", "publicKey": clientPublicKey,
            "commitment": PairingStore.pairingCommitment(clientPublicKey: clientPublicKey, clientNonce: clientNonce)
        ])
        let pendingResponse = await host.handle(HostRequest(method: "POST", path: "/api/pairing/request", body: body,
                                                            local: false, direct: false, directToken: nil,
                                                            clientIP: "100.64.0.2", hostHeader: "host"))
        let pending = try XCTUnwrap(try JSONSerialization.jsonObject(with: pendingResponse.body) as? [String: Any])
        let requestID = try XCTUnwrap(pending["requestID"] as? String)
        _ = await host.handle(HostRequest(method: "POST", path: "/api/pairing/\(requestID)/reveal",
                                          body: try JSONSerialization.data(withJSONObject: ["nonce": clientNonce.base64EncodedString()]),
                                          local: false, direct: false, directToken: nil,
                                          clientIP: "100.64.0.2", hostHeader: "host"))
        let deviceID = try XCTUnwrap(pending["deviceID"] as? String)
        _ = try host.confirmPairing(requestID: requestID)
        let nonce = "future-" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let timestamp = String(wall.timeIntervalSince1970 + 55)
        let digest = SHA256.hash(data: Data()).map { String(format: "%02x", $0) }.joined()
        let message = Data("\(timestamp)\n\(nonce)\nGET\n/api/status\n\(digest)".utf8)
        let signature = try key.signature(for: message).base64EncodedString()
        XCTAssertTrue(host.pairing.verifyDigest(deviceID: deviceID, timestamp: timestamp, nonce: nonce,
                                                method: "GET", path: "/api/status", bodyHash: digest,
                                                signature: signature))
        wall = wall.addingTimeInterval(61)
        uptime += 61_000_000_000
        XCTAssertFalse(host.pairing.verifyDigest(deviceID: deviceID, timestamp: timestamp, nonce: nonce,
                                                 method: "GET", path: "/api/status", bodyHash: digest,
                                                 signature: signature))
    }

    @MainActor
    func testPasscodeLoginIsRememberedOnlyWhenEveryConditionHolds() async throws {
        let host = HostController(displays: PlatformDisplays(settingsURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        host.directConfig = DirectNetworkConfig(enabled: true, port: 7444, token: "A3K9M7")
        var prompts = 0, notices = 0
        let center = NotificationCenter.default
        let observers = [
            center.addObserver(forName: .tailRemotePairingPending, object: host, queue: nil) { _ in prompts += 1 },
            center.addObserver(forName: .tailRemotePairingChanged, object: host, queue: nil) { note in
                if note.userInfo?["action"] as? String == "remembered" { notices += 1 }
            }
        ]
        defer { observers.forEach(center.removeObserver) }
        func call(_ method: String, _ path: String, _ body: [String: Any]? = nil, direct: Bool = true, local: Bool = false,
                  headers: [String: String] = [:]) async throws -> (status: Int, json: [String: Any]) {
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
            let response = await host.handle(HostRequest(method: method, path: path, body: data, local: local, direct: direct, directToken: nil,
                                                         clientIP: "192.168.1.8", hostHeader: "host", headers: headers))
            return (response.status, try JSONSerialization.jsonObject(with: response.body) as? [String: Any] ?? [:])
        }
        /// 走一遍 request → reveal，返回 reveal 的响应。
        func pair(_ id: String, key: Curve25519.Signing.PrivateKey = .init(), passcode: Any? = "a3k-9m7", skew: Double = 0,
                  direct: Bool = true, headers: [String: String] = [:]) async throws -> (status: Int, json: [String: Any]) {
            let publicKey = key.publicKey.rawRepresentation.base64EncodedString(), nonce = Data(repeating: 9, count: 32)
            let request = try await call("POST", "/api/pairing/request", [
                "deviceID": id, "name": id, "publicKey": publicKey,
                "commitment": PairingStore.pairingCommitment(clientPublicKey: publicKey, clientNonce: nonce)], direct: direct)
            var body: [String: Any] = ["nonce": nonce.base64EncodedString(), "timestamp": Date().timeIntervalSince1970 + skew]
            body["passcode"] = passcode
            return try await call("POST", "/api/pairing/\(try XCTUnwrap(request.json["requestID"] as? String))/reveal", body, direct: direct, headers: headers)
        }
        func reason(_ r: (status: Int, json: [String: Any])) -> String? {
            r.status == 200 && r.json["trusted"] as? Bool == false ? r.json["reason"] as? String : nil
        }

        let direct = try await call("GET", "/api/status"), tailnet = try await call("GET", "/api/status", direct: false)
        XCTAssertEqual(direct.json["pairingByPasscode"] as? Bool, true)
        XCTAssertNil(tailnet.json["pairingByPasscode"], "Tailscale 访问没有核对过口令")

        var refused = [try await reason(pair("wrong-code-1", passcode: "B3K9M7")), try await reason(pair("empty-code-1", passcode: "")),
                       try await reason(pair("clock-ahead-1", skew: 75)), try await reason(pair("clock-behind-1", skew: -75)),
                       try await reason(pair("tailnet-dev-1", direct: false))]
        XCTAssertEqual(refused, ["passcode", "passcode", "clock", "clock", "unavailable"])
        let malformed = try await pair("bad-type-1", passcode: 123456)
        XCTAssertEqual(malformed.status, 400)
        XCTAssertTrue(host.pairedDevices.isEmpty)
        XCTAssertEqual(prompts, 0, "带口令的请求不弹核对窗口")

        let key = Curve25519.Signing.PrivateKey()
        let trusted = try await pair("phone-0001", key: key)
        XCTAssertEqual(trusted.status, 200)
        XCTAssertEqual(trusted.json["trusted"] as? Bool, true)
        XCTAssertEqual(host.pairedDevices.map(\.id), ["phone-0001"])
        let again = try await pair("phone-0001", key: key)
        XCTAssertEqual(again.json["trusted"] as? Bool, true)
        XCTAssertEqual(notices, 1, "同一台设备再次输口令不重复提示")

        // 换一把密钥冒用同一个编号，不能顶替原来的设备。
        refused = [try await reason(pair("phone-0001"))]
        XCTAssertEqual(refused, ["device"])
        XCTAssertEqual(host.pairedDevices.first?.publicKey, key.publicKey.rawRepresentation.base64EncodedString())

        // 不带口令仍走核对流程。
        let legacy = try await pair("old-client-1", passcode: nil)
        XCTAssertNil(legacy.json["trusted"])
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(host.pairedDevices.count, 1)

        // 重置口令后旧口令不能再被记住；重置时可以保留或移除已记住的设备。
        var failure: String?
        await withCheckedContinuation { done in host.resetPasscode { failure = $0; done.resume() } }
        XCTAssertNil(failure)
        XCTAssertEqual(host.pairedDevices.count, 1)
        refused = [try await reason(pair("late-comer-1"))]
        XCTAssertEqual(refused, ["passcode"])
        await withCheckedContinuation { done in host.resetPasscode(thenForget: { host.revokeAllPairings() }) { failure = $0; done.resume() } }
        XCTAssertNil(failure)
        XCTAssertTrue(host.pairedDevices.isEmpty)

        host.directConfig.enabled = false
        refused = [try await reason(pair("disabled-dev-1", passcode: host.directConfig.token))]
        XCTAssertEqual(refused, ["unavailable"])
    }

    func testSameAccountNeedsMatchingUntaggedOwners() throws {
        // 两个编号只差 1，转成浮点数后会相等。
        let me = 9_007_199_254_740_992, near = 9_007_199_254_740_993
        func check(own: [String: Any], peer: [String: Any]?, state: String = "Running", ip: String = "100.64.0.2") throws -> Bool? {
            var peers: [String: Any] = [:]
            if let peer { peers["k"] = peer.merging(["TailscaleIPs": ["100.64.0.2"]]) { a, _ in a } }
            let data = try JSONSerialization.data(withJSONObject: ["BackendState": state, "Self": own, "Peer": peers])
            return TSAccess.sameAccount(statusJSON: data, clientIP: ip)
        }
        XCTAssertEqual(try check(own: ["UserID": me], peer: ["UserID": me]), true)
        XCTAssertEqual(try check(own: ["UserID": me, "Tags": []], peer: ["UserID": me, "ShareeNode": false]), true)
        XCTAssertEqual(try check(own: ["UserID": me], peer: ["UserID": near]), false)
        XCTAssertEqual(try check(own: ["UserID": me], peer: ["UserID": me, "Tags": ["tag:x"]]), false)
        XCTAssertEqual(try check(own: ["UserID": me, "Tags": ["tag:x"]], peer: ["UserID": me]), false)
        XCTAssertEqual(try check(own: ["UserID": me], peer: ["UserID": me, "ShareeNode": true]), false)
        XCTAssertEqual(try check(own: [:], peer: [:]), false, "都没有编号不算相同")
        XCTAssertEqual(try check(own: ["UserID": 0], peer: ["UserID": 0]), false)
        XCTAssertEqual(try check(own: ["UserID": me], peer: nil), false)
        XCTAssertEqual(try check(own: ["UserID": me], peer: ["UserID": me], ip: "100.64.0.3"), false)
        XCTAssertNil(try check(own: ["UserID": me], peer: ["UserID": me], state: "Stopped"))
        XCTAssertNil(TSAccess.sameAccount(statusJSON: Data("oops".utf8), clientIP: "100.64.0.2"))
    }

    @MainActor
    func testSameTailscaleAccountIsRememberedWithoutAPasscode() async throws {
        let host = HostController(displays: PlatformDisplays(settingsURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        host.directConfig = DirectNetworkConfig(enabled: true, port: 7444, token: "A3K9M7")
        var same: Bool? = true, asked: [String] = [], prompts = 0, during: (() async -> Void)?
        host.sameTailscaleAccount = { asked.append($0); await during?(); return same }
        let observer = NotificationCenter.default.addObserver(forName: .tailRemotePairingPending, object: host, queue: nil) { _ in prompts += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        func call(_ method: String, _ path: String, _ body: [String: Any]? = nil, direct: Bool = false, local: Bool = false,
                  headers: [String: String] = [:]) async throws -> (status: Int, json: [String: Any]) {
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
            let response = await host.handle(HostRequest(method: method, path: path, body: data, local: local, direct: direct, directToken: nil,
                                                         clientIP: "100.64.0.2", hostHeader: "host", headers: headers))
            return (response.status, try JSONSerialization.jsonObject(with: response.body) as? [String: Any] ?? [:])
        }
        let nonce = Data(repeating: 9, count: 32)
        func request(_ id: String, _ key: Curve25519.Signing.PrivateKey = .init()) async throws -> String {
            let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
            let r = try await call("POST", "/api/pairing/request", ["deviceID": id, "name": id, "publicKey": publicKey,
                "commitment": PairingStore.pairingCommitment(clientPublicKey: publicKey, clientNonce: nonce)])
            return try XCTUnwrap(r.json["requestID"] as? String)
        }
        func reveal(_ id: String, _ extra: [String: Any] = ["account": true], skew: Double = 0, direct: Bool = false,
                    local: Bool = false) async throws -> (status: Int, json: [String: Any]) {
            let body = ["nonce": nonce.base64EncodedString(), "timestamp": Date().timeIntervalSince1970 + skew].merging(extra) { $1 }
            return try await call("POST", "/api/pairing/\(id)/reveal", body, direct: direct, local: local)
        }

        let flags = [try await call("GET", "/api/status"), try await call("GET", "/api/status", direct: true), try await call("GET", "/api/status", local: true)]
        XCTAssertEqual(flags.map { $0.json["pairingByAccount"] as? Bool }, [true, nil, nil])

        var reasons: [String?] = []
        same = false
        reasons.append(try await reveal(request("other-acct-1")).json["reason"] as? String)
        same = nil
        reasons.append(try await reveal(request("no-status-01")).json["reason"] as? String)
        same = true
        reasons.append(try await reveal(request("clock-ahead-1"), skew: 75).json["reason"] as? String)
        let before = asked.count
        reasons.append(try await reveal(request("direct-dev-1"), direct: true).json["reason"] as? String)
        reasons.append(try await reveal(request("local-dev-01"), local: true).json["reason"] as? String)
        XCTAssertEqual(reasons, ["account", "unavailable", "clock", "unavailable", "unavailable"])
        XCTAssertEqual(asked.count, before, "不是从 Tailscale 来的，不必查账号")
        let bad: [[String: Any]] = [["account": false], ["account": "yes"], ["account": true, "passcode": "A3K9M7"]]
        for extra in bad {
            let r = try await reveal(request("bad-body-01"), extra)
            XCTAssertEqual(r.status, 400)
        }
        XCTAssertTrue(host.pairedDevices.isEmpty)

        // 查账号期间，同一个请求不能再用，也不能在本机被点允许。
        let key = Curve25519.Signing.PrivateKey(), id = try await request("phone-0001", key)
        var again = 0, confirmed = true
        during = {
            again = (try? await reveal(id))?.status ?? 0
            confirmed = (try? host.confirmPairing(requestID: id)) != nil
        }
        let trusted = try await reveal(id)
        during = nil
        XCTAssertEqual(trusted.json["trusted"] as? Bool, true)
        XCTAssertEqual(again, 404)
        XCTAssertFalse(confirmed)
        XCTAssertEqual(host.pairedDevices.map(\.id), ["phone-0001"])
        XCTAssertEqual(Set(asked), ["100.64.0.2"])
        let stolen = try await reveal(request("phone-0001"))
        XCTAssertEqual(stolen.json["reason"] as? String, "device")
        XCTAssertEqual(prompts, 0)

        // 不带 account 的仍走核对流程；移除后说明是被移除了。
        let legacy = try await reveal(request("old-client-1"), [:])
        XCTAssertNil(legacy.json["trusted"])
        XCTAssertEqual(prompts, 1)
        XCTAssertTrue(host.revokePairing(deviceID: "phone-0001"))
        let gone = try await call("GET", "/api/status", headers: ["x-tailremote-device-id": "phone-0001"])
        XCTAssertEqual(gone.status, 401)
        XCTAssertEqual(gone.json["code"] as? String, "pairing_revoked")
    }

    @MainActor
    func testRememberFailsClosedWhenTheKeychainCannotSave() async throws {
        let identity = try JSONSerialization.data(withJSONObject: [
            "privateKey": Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString(), "devices": []])
        let store = PairingStore(storage: .init(read: { (errSecSuccess, identity) }, add: { _ in errSecSuccess }, update: { _ in errSecInteractionNotAllowed }))
        await store.load()
        let host = HostController(displays: PlatformDisplays(settingsURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), pairing: store)
        host.directConfig = DirectNetworkConfig(enabled: true, port: 7444, token: "A3K9M7")
        let publicKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString(), nonce = Data(repeating: 9, count: 32)
        func post(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
            let response = await host.handle(HostRequest(method: "POST", path: path, body: try JSONSerialization.data(withJSONObject: body), local: false,
                                                         direct: true, directToken: nil, clientIP: "192.168.1.8", hostHeader: "host"))
            return try JSONSerialization.jsonObject(with: response.body) as? [String: Any] ?? [:]
        }
        let pending = try await post("/api/pairing/request", ["deviceID": "phone-0001", "name": "手机", "publicKey": publicKey,
            "commitment": PairingStore.pairingCommitment(clientPublicKey: publicKey, clientNonce: nonce)])
        let result = try await post("/api/pairing/\(try XCTUnwrap(pending["requestID"] as? String))/reveal",
                                    ["nonce": nonce.base64EncodedString(), "passcode": "A3K9M7", "timestamp": Date().timeIntervalSince1970])
        XCTAssertEqual(result["trusted"] as? Bool, false)
        XCTAssertEqual(result["reason"] as? String, "storage")
        XCTAssertTrue(store.devices.isEmpty)
    }

    @MainActor
    func testRevocationSessionFilterOnlyClosesTheRevokedPairingDevice() {
        XCTAssertTrue(MediaEngine.sessionMatchesPairing("device-a", revokedDeviceID: "device-a"))
        XCTAssertFalse(MediaEngine.sessionMatchesPairing("device-b", revokedDeviceID: "device-a"))
        XCTAssertFalse(MediaEngine.sessionMatchesPairing(nil, revokedDeviceID: "device-a"))
    }
}

