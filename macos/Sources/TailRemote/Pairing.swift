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
    private static let maxClockSkew: TimeInterval = 60
    private static let nonceTTL: TimeInterval = maxClockSkew * 2 + 5
    private var recentNonces: [String: UInt64] = [:]
    var nowProvider: () -> (Date, UInt64) = {
        (Date(), UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000))
    }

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
        let (now, nowUptime) = nowProvider()
        let ttlNs = UInt64(Self.nonceTTL * 1_000_000_000)
        recentNonces = recentNonces.filter { nowUptime >= $0.value && nowUptime - $0.value <= ttlNs }
        guard nonce.range(of: "^[A-Za-z0-9_-]{16,128}$", options: .regularExpression) != nil,
              let seconds = Double(timestamp), abs(now.timeIntervalSince1970 - seconds) <= Self.maxClockSkew,
              let device = device(id: deviceID), let keyData = Data(base64Encoded: device.publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let sig = Data(base64Encoded: signature) else { return false }
        let nonceKey = deviceID + ":" + nonce
        guard !consumeNonce || recentNonces[nonceKey] == nil else { return false }
        let message = Data("\(timestamp)\n\(nonce)\n\(method.uppercased())\n\(path)\n\(bodyHash)".utf8)
        guard key.isValidSignature(sig, for: message) else { return false }
        if consumeNonce { recentNonces[nonceKey] = nowUptime }
        return true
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

    static func fingerprint(_ publicKey: Data) -> String {
        SHA256.hash(data: publicKey).map { String(format: "%02x", $0) }.joined()
    }

    private var privateKey: Curve25519.Signing.PrivateKey? {
        guard let data = Data(base64Encoded: state.privateKey) else { return nil }
        return try? Curve25519.Signing.PrivateKey(rawRepresentation: data)
    }

    // 测试和隔离冒烟设置了 TAILREMOTE_SETTINGS_PATH 时不碰登录钥匙串：否则会读写正式 app 的条目并弹授权框卡住测试。
    #if !TAILREMOTE_RELEASE_APP
    private static var memory: Data?
    private static var isolated: Bool { ProcessInfo.processInfo.environment["TAILREMOTE_SETTINGS_PATH"]?.isEmpty == false }
    #endif

    private func save() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        #if !TAILREMOTE_RELEASE_APP
        if Self.isolated { Self.memory = data; return }
        #endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        let update = [kSecValueData as String: data]
        if SecItemUpdate(query as CFDictionary, update as CFDictionary) == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            _ = SecItemAdd(item as CFDictionary, nil)
        }
    }

    private static func readKeychain() -> Data? {
        #if !TAILREMOTE_RELEASE_APP
        if isolated { return memory }
        #endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }
}

