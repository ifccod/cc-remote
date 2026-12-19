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
    func testRevocationSessionFilterOnlyClosesTheRevokedPairingDevice() {
        XCTAssertTrue(MediaEngine.sessionMatchesPairing("device-a", revokedDeviceID: "device-a"))
        XCTAssertFalse(MediaEngine.sessionMatchesPairing("device-b", revokedDeviceID: "device-a"))
        XCTAssertFalse(MediaEngine.sessionMatchesPairing(nil, revokedDeviceID: "device-a"))
    }
}

