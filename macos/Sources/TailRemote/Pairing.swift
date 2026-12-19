import CryptoKit
import Foundation
import Security

extension Notification.Name {
    static let tailRemotePairingPending = Notification.Name("TailRemotePairingPending")
    static let tailRemotePairingChanged = Notification.Name("TailRemotePairingChanged")
}

struct PairingDevice: Codable, Sendable {
    let id: String
    var name: String
    let publicKey: String
    let fingerprint: String
    let pairedAt: Date
}

private struct PairingState: Codable {
    var privateKey: String
    var devices: [PairingDevice]
}

/// Host identity and trusted controller keys. The private identity key and
/// trusted public keys are kept in Keychain, never in the JSON settings file.
@MainActor
final class PairingStore {
    private static let service = "com.ifccod.lanremote.pairing"
    private static let account = "host"
    private var state: PairingState
    private var recentNonces: [String: Date] = [:]

    init() {
        if let data = Self.readKeychain(), let decoded = try? JSONDecoder().decode(PairingState.self, from: data),
           let _ = try? Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: decoded.privateKey) ?? Data()) {
            state = decoded
        } else {
            let key = Curve25519.Signing.PrivateKey()
            state = PairingState(privateKey: key.rawRepresentation.base64EncodedString(), devices: [])
            save()
        }
    }

    var publicKey: String {
        guard let key = privateKey else { return "" }
        return key.publicKey.rawRepresentation.base64EncodedString()
    }

    var fingerprint: String { Self.fingerprint(Data(base64Encoded: publicKey) ?? Data()) }
    var devices: [PairingDevice] { state.devices }

    func signHostIdentity(_ message: Data) -> String? {
        guard let key = privateKey, let signature = try? key.signature(for: message) else { return nil }
        return signature.base64EncodedString()
    }

    func add(_ device: PairingDevice) {
        state.devices.removeAll { $0.id == device.id }
        state.devices.append(device)
        save()
    }

    @discardableResult
    func revoke(id: String) -> Bool {
        let before = state.devices.count
        state.devices.removeAll { $0.id == id }
        if state.devices.count != before { save(); return true }
        return false
    }

    func device(id: String) -> PairingDevice? { state.devices.first { $0.id == id } }

    func verify(deviceID: String, timestamp: String, nonce: String, method: String, path: String, body: Data, signature: String) -> Bool {
        let bodyHash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        return verifyDigest(deviceID: deviceID, timestamp: timestamp, nonce: nonce, method: method,
                            path: path, bodyHash: bodyHash, signature: signature)
    }

    func verifyDigest(deviceID: String, timestamp: String, nonce: String, method: String,
                      path: String, bodyHash: String, signature: String, consumeNonce: Bool = true) -> Bool {
        let now = Date()
        recentNonces = recentNonces.filter { now.timeIntervalSince($0.value) <= 60 }
        guard nonce.range(of: "^[A-Za-z0-9_-]{16,128}$", options: .regularExpression) != nil,
              let seconds = Double(timestamp), abs(now.timeIntervalSince1970 - seconds) <= 60,
              let device = device(id: deviceID), let keyData = Data(base64Encoded: device.publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let sig = Data(base64Encoded: signature) else { return false }
        let nonceKey = deviceID + ":" + nonce
        guard !consumeNonce || recentNonces[nonceKey] == nil else { return false }
        let message = Data("\(timestamp)\n\(nonce)\n\(method.uppercased())\n\(path)\n\(bodyHash)".utf8)
        guard key.isValidSignature(sig, for: message) else { return false }
        if consumeNonce { recentNonces[nonceKey] = now }
        return true
    }

    static func fingerprint(_ publicKey: Data) -> String {
        SHA256.hash(data: publicKey).map { String(format: "%02x", $0) }.joined()
    }

    private var privateKey: Curve25519.Signing.PrivateKey? {
        guard let data = Data(base64Encoded: state.privateKey) else { return nil }
        return try? Curve25519.Signing.PrivateKey(rawRepresentation: data)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }

    private static func readKeychain() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }
}

