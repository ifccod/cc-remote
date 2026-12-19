import CryptoKit
import Foundation
import XCTest
@testable import TailRemote

final class PairingTests: XCTestCase {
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
        let requestBody = try JSONSerialization.data(withJSONObject: [
            "deviceID": deviceID,
            "name": "测试控制端",
            "publicKey": key.publicKey.rawRepresentation.base64EncodedString()
        ])
        let request = HostRequest(method: "POST", path: "/api/pairing/request", body: requestBody,
                                  local: false, direct: false, directToken: nil, clientIP: "100.64.0.2", hostHeader: "host")
        let pendingResponse = await host.handle(request)
        XCTAssertEqual(pendingResponse.status, 200)
        let pending = try XCTUnwrap(try JSONSerialization.jsonObject(with: pendingResponse.body) as? [String: Any])
        let requestID = try XCTUnwrap(pending["requestID"] as? String)
        let hostPublicKey = try XCTUnwrap(pending["hostPublicKey"] as? String)
        let clientPublicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let code = PairingStore.pairingCode(hostPublicKey: hostPublicKey, clientPublicKey: clientPublicKey, requestID: requestID)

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
}

