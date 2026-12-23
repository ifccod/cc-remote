import CryptoKit
import Foundation
import Security

extension Notification.Name {
    static let tailRemotePairingPending = Notification.Name("TailRemotePairingPending")
    static let tailRemotePairingChanged = Notification.Name("TailRemotePairingChanged")
}

struct PairingDevice: Codable, Equatable, Sendable {
    let id: String
    var name: String
    let publicKey: String
    let fingerprint: String
    let pairedAt: Date
}

private struct PairingState: Codable, Sendable {
    var privateKey: String
    var devices: [PairingDevice]
}

/// Host identity and trusted controller keys. The private identity key and
/// trusted public keys are kept in Keychain, never in the JSON settings file.
@MainActor
final class PairingStore {
    struct Storage: Sendable {
        let read: @Sendable () -> (OSStatus, Data?)
        let add: @Sendable (Data) -> OSStatus
        let update: @Sendable (Data) -> OSStatus
    }
    private let storage: Storage
    private var state: PairingState?
    private(set) var loading = false
    var ready: Bool { state != nil }
    var status: String { ready ? "ready" : (loading ? "loading" : "unavailable") }
    static let maxDevices = 64 // 与 shared/cc_pairing.h 一致
    static let maxClockSkew: TimeInterval = 60
    private static let nonceTTL: TimeInterval = maxClockSkew * 2 + 5
    private var recentNonces: [String: UInt64] = [:]
    var nowProvider: () -> (Date, UInt64) = {
        (Date(), UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000))
    }

    init(storage: Storage? = nil) {
        if let storage { self.storage = storage; return }
        #if !TAILREMOTE_RELEASE_APP
        if ProcessInfo.processInfo.environment["TAILREMOTE_SETTINGS_PATH"]?.isEmpty == false {
            self.storage = Storage(read: { (errSecItemNotFound, nil) }, add: { _ in errSecSuccess }, update: { _ in errSecSuccess })
            state = Self.newIdentity()
            return
        }
        #endif
        self.storage = Self.keychain
    }

    /// 私钥和每台可信设备的公钥都要能解析。
    nonisolated static func isValidState(_ data: Data) -> Bool {
        guard let state = try? JSONDecoder().decode(PairingState.self, from: data),
              let raw = Data(base64Encoded: state.privateKey),
              (try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)) != nil else { return false }
        return state.devices.allSatisfy { device in
            Data(base64Encoded: device.publicKey).flatMap { try? Curve25519.Signing.PublicKey(rawRepresentation: $0) } != nil
        }
    }

    private nonisolated static func newIdentity() -> PairingState {
        let key = Curve25519.Signing.PrivateKey()
        return PairingState(privateKey: key.rawRepresentation.base64EncodedString(), devices: [])
    }

    // 仅正式启动或用户重试时读取；构建自检不启动读取，授权弹窗不阻塞主线程。
    func load() async {
        guard !ready, !loading else { return }
        loading = true
        defer { loading = false }
        let storage = self.storage
        state = await Task.detached(priority: .userInitiated) { () -> PairingState? in
            let (status, data) = storage.read()
            if status == errSecItemNotFound {
                let fresh = Self.newIdentity()
                guard let bytes = try? JSONEncoder().encode(fresh), storage.add(bytes) == errSecSuccess else { return nil }
                return fresh
            }
            guard status == errSecSuccess, let data,
                  let saved = try? JSONDecoder().decode(PairingState.self, from: data),
                  let raw = Data(base64Encoded: saved.privateKey),
                  (try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)) != nil else { return nil }
            return saved
        }.value
    }

    var publicKey: String {
        guard let key = privateKey else { return "" }
        return key.publicKey.rawRepresentation.base64EncodedString()
    }

    var fingerprint: String { privateKey.map { Self.fingerprint($0.publicKey.rawRepresentation) } ?? "" }
    var devices: [PairingDevice] { state?.devices ?? [] }

    func signHostIdentity(_ message: Data) -> String? {
        guard let key = privateKey, let signature = try? key.signature(for: message) else { return nil }
        return signature.base64EncodedString()
    }

    @discardableResult
    func add(_ device: PairingDevice) -> Bool {
        guard var next = state else { return false }
        next.devices.removeAll { $0.id == device.id }
        guard next.devices.count < Self.maxDevices else { return false }
        next.devices.append(device)
        return save(next)
    }

    @discardableResult
    func revoke(id: String) -> Bool {
        guard var next = state, next.devices.contains(where: { $0.id == id }) else { return false }
        next.devices.removeAll { $0.id == id }
        return save(next)
    }

    func revokeAll() -> Bool {
        guard var next = state else { return false }
        next.devices.removeAll()
        return save(next)
    }

    func device(id: String) -> PairingDevice? { devices.first { $0.id == id } }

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
        guard let state, let data = Data(base64Encoded: state.privateKey) else { return nil }
        return try? Curve25519.Signing.PrivateKey(rawRepresentation: data)
    }

    private func save(_ next: PairingState) -> Bool {
        guard !KeychainHandoff.frozen, let state, next.privateKey == state.privateKey,
              let data = try? JSONEncoder().encode(next), storage.update(data) == errSecSuccess else { return false }
        self.state = next
        return true
    }

    private nonisolated static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: KeychainHandoff.hostService,
         kSecAttrAccount as String: KeychainHandoff.hostAccount,
         kSecAttrSynchronizable as String: false]
    }

    private static let keychain = Storage(read: {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        return (status, result as? Data)
    }, add: { data in
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil)
    }, update: { data in
        SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    })
}
