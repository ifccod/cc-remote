import AppKit
import CryptoKit
import IOKit
import ServiceManagement

@MainActor
final class HostController {
    static let localDeviceType: String = {
        let battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if battery != IO_OBJECT_NULL {
            IOObjectRelease(battery)
            return "laptop"
        }
        return "desktop"
    }()
    let displays: PlatformDisplays
    let transfer = PlatformTransfer()
    let dropProbe = DropTargetProbe()
    var nativeFileDrag = NativeFileDrag()

    init(displays: PlatformDisplays? = nil, pairing: PairingStore? = nil) {
        self.displays = displays ?? PlatformDisplays()
        self.pairing = pairing ?? PairingStore()
    }
    lazy var pasteAtAction: @MainActor (_ normX: Double, _ normY: Double, _ displayID: CGDirectDisplayID) async -> Bool = { [weak self] normX, normY, displayID in
        guard let self else { return false }
        return await self.dropProbe.pasteAt(normX: normX, normY: normY, displayID: displayID)
    }
    private var deviceName: String { Host.current().localizedName ?? "Mac" }
    var access: TSAccess?
    var sameTailscaleAccount: (_ clientIP: String) async -> Bool? = { await TSAccess.sameAccount(clientIP: $0) }
    // 一体版由控制端注入：本机是否正在控制指定配对指纹的主机。
    var isViewingHost: (String) -> Bool = { _ in false }
    let pairing: PairingStore
    var networkError: String?
    var displayError: String?
    var directConfig: DirectNetworkConfig = SettingsStore.loadDirectNetwork()
    private var directListening = false
    var directError: String?
    var onDirectConfigChanged: ((DirectNetworkConfig, @escaping @MainActor (Error?) -> Void) -> Void)?
    private var directUpdating = false
    private var directWaiters: [@MainActor () -> Void] = []
    private var restoreTask: Task<Void, Never>?
    private var restoreTaskID: UInt64 = 0
    private var temporaryCleanup: Task<Void, Never>?
    private var pendingVirtualUsers = 0
    lazy var displayInUse: (CGDirectDisplayID) -> Bool = { [weak self] id in self?.media.usesDisplay(id) ?? true }
    var temporaryOfferTimeout: Duration = .seconds(30)
    private struct PendingPairing {
        let id: String
        let deviceID: String
        let name: String
        let publicKey: String
        let fingerprint: String
        let commitment: String
        let hostNonce: Data
        var revealed: Bool
        let code: String
        let expiresAt: Date
    }
    private struct OfferResponse {
        let payload: [String: Any]
        let hostSignature: String?
    }
    private var pendingPairings: [String: PendingPairing] = [:]
    var displayRestoreDelay: Duration = .seconds(3)
    /// Main-actor-only local pairing controls used by the host UI.
    var pairedDevices: [PairingDevice] { pairing.devices }

    private func prunePendingPairings() {
        let now = Date()
        for (id, pending) in pendingPairings where pending.expiresAt <= now {
            pendingPairings.removeValue(forKey: id)
            NotificationCenter.default.post(name: .tailRemotePairingChanged, object: self,
                                            userInfo: ["action": "expired", "requestID": id])
        }
    }

    @discardableResult
    func confirmPairing(requestID: String, code: String? = nil) throws -> PairingDevice {
        prunePendingPairings()
        guard let pending = pendingPairings[requestID] else {
            throw PlatformError("Pairing request expired.", status: 404)
        }
        guard pending.revealed else {
            throw PlatformError("Pairing request has not completed its commitment reveal.", status: 403)
        }
        if let code, code != pending.code { throw PlatformError("Pairing confirmation code does not match.", status: 403) }
        let device = PairingDevice(id: pending.deviceID, name: pending.name, publicKey: pending.publicKey,
                                   fingerprint: pending.fingerprint, pairedAt: Date())
        guard pairing.add(device) else { throw PlatformError("无法保存可信设备，请检查主机钥匙串授权。", status: 503) }
        pendingPairings.removeValue(forKey: requestID)
        NotificationCenter.default.post(name: .tailRemotePairingChanged, object: self,
                                        userInfo: ["action": "confirmed", "requestID": requestID, "deviceID": device.id])
        return device
    }

    func rejectPairing(requestID: String) {
        prunePendingPairings()
        guard let pending = pendingPairings.removeValue(forKey: requestID) else { return }
        NotificationCenter.default.post(name: .tailRemotePairingChanged, object: self,
                                        userInfo: ["action": "rejected", "requestID": requestID, "deviceID": pending.deviceID])
    }

    func revokePairing(deviceID: String) -> Bool {
        guard pairing.revoke(id: deviceID) else { return false }
        didRevoke(deviceID)
        return true
    }

    private func didRevoke(_ deviceID: String) {
        media.closeSessions(pairingDeviceID: deviceID)
        NotificationCenter.default.post(name: .tailRemotePairingChanged, object: self,
                                        userInfo: ["action": "revoked", "deviceID": deviceID])
    }

    func revokeAllPairings() -> Bool {
        let ids = pairing.devices.map(\.id)
        guard !ids.isEmpty else { return true }
        guard pairing.revokeAll() else { return false }
        ids.forEach(didRevoke)
        return true
    }

    /// 先换口令再移除设备：反过来的话，中间这段时间旧口令还能让设备重新被记住。
    func resetPasscode(thenForget forget: @escaping @MainActor () -> Bool = { true }, completion: @escaping @MainActor (String?) -> Void) {
        updateDirect(rotateToken: true) { result in
            switch result {
            case .failure(let error): completion("口令没有重置：" + error.localizedDescription)
            case .success: completion(forget() ? nil : "口令已重置，但没能移除已记住的设备。请检查钥匙串授权，再从列表里移除。")
            }
        }
    }

    /// 控制端在 reveal 里又带了一次口令，表示要主机记住它。返回不记的原因，nil 表示口令对。
    private func refusal(passcode: String, req: HostRequest) -> String? {
        // 带签名头的已经是可信设备；Tailscale 和本机请求没有核对过口令，不能借这里试口令。
        guard req.direct, !req.local, directConfig.enabled, req.headers["x-tailremote-device-id"] == nil else { return "unavailable" }
        guard !directConfig.token.isEmpty,
              DirectNetworkConfig.tokenMatches(passcode.trimmingCharacters(in: .whitespacesAndNewlines), expected: directConfig.token) else { return "passcode" }
        return nil
    }

    /// 经 Tailscale 进来、和主机同一账号的设备不用口令。对方地址由 Tailscale 给出，控制端改不了。
    private func accountRefusal(_ req: HostRequest) async -> String? {
        guard !req.direct, !req.local, req.headers["x-tailremote-device-id"] == nil, let ip = req.clientIP,
              let same = await sameTailscaleAccount(ip) else { return "unavailable" }
        return same ? nil : "account"
    }

    /// 核对过口令或账号之后记住设备。返回不记的原因，nil 表示已记住。
    private func remember(_ pending: PendingPairing, body: [String: Any]) -> String? {
        // 时间差太多时，记住后的每次签名都会被拒，反而连不上。
        guard let timestamp = (body["timestamp"] as? NSNumber)?.doubleValue,
              abs(pairing.nowProvider().0.timeIntervalSince1970 - timestamp) <= PairingStore.maxClockSkew else { return "clock" }
        // 设备编号在局域网里是明文，不能让别的密钥顶替已记住的设备。
        let known = pairing.device(id: pending.deviceID)
        guard known == nil || known?.publicKey == pending.publicKey else { return "device" }
        pendingPairings[pending.id] = pending
        defer { pendingPairings.removeValue(forKey: pending.id) }
        guard let device = try? confirmPairing(requestID: pending.id) else { return "storage" }
        if known == nil {
            NotificationCenter.default.post(name: .tailRemotePairingChanged, object: self,
                                            userInfo: ["action": "remembered", "deviceID": device.id, "name": device.name])
        }
        return nil
    }
    lazy var media: MediaEngine = {
        let engine = MediaEngine()
        engine.displayKey = { [weak self] in self?.displays.stableID($0) }
        engine.onAllSessionsClosed = { [weak self] in
            self?.scheduleDisplayRestore()
        }
        engine.onSessionCountChanged = { [weak self] count in
            if count > 0 { self?.cancelDisplayRestore() }
            self?.updateTemporaryCleanup()
            self?.transfer.setWatching(count > 0)
        }
        transfer.onClipboardEvent = { [weak engine] json in
            engine?.broadcast(json)
        }
        AppUpdater.shared.onStateChanged = { [weak engine] update in
            if let data = try? JSONSerialization.data(withJSONObject: ["type": "host-update-state", "update": update]),
               let json = String(data: data, encoding: .utf8) {
                engine?.broadcast(json)
            }
        }
        return engine
    }()

    // 建屏与 offer 分两次请求。留出协商时间；使用后只等一次重连宽限期。
    private func updateTemporaryCleanup(awaitingOffer: Bool = false) {
        guard let id = displays.temporaryVirtualID else { return }
        let busy = pendingVirtualUsers > 0 || displayInUse(id)
        if busy || awaitingOffer {
            temporaryCleanup?.cancel()
            temporaryCleanup = nil
        }
        guard !busy, temporaryCleanup == nil else { return }
        let delay = awaitingOffer ? temporaryOfferTimeout : displayRestoreDelay
        temporaryCleanup = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.temporaryCleanup = nil
            guard self.displays.temporaryVirtualID == id, self.pendingVirtualUsers == 0, !self.displayInUse(id) else { return }
            do { try self.displays.removeVirtual() }
            catch { self.displayError = error.localizedDescription }
        }
    }

    private func cancelDisplayRestore() {
        restoreTask?.cancel()
    }

    private func waitForCancelledDisplayRestore() async {
        while let task = restoreTask {
            task.cancel()
            await task.value
        }
    }

    func scheduleDisplayRestore() {
        let previous = restoreTask
        previous?.cancel()
        restoreTaskID &+= 1
        let id = restoreTaskID
        let delay = displayRestoreDelay
        restoreTask = Task { @MainActor [weak self] in
            defer {
                if self?.restoreTaskID == id { self?.restoreTask = nil }
            }
            if let previous { await previous.value }
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.restoreTaskID == id, self.media.sessionCount == 0 else { return }
            await self.displays.restoreMatchedModes()
        }
    }

    @inline(never)
    private func buildNextDirectConfig(enabled: Bool?, port: UInt16?, rotateToken: Bool) throws -> DirectNetworkConfig {
        var next = directConfig
        if let enabled { next.enabled = enabled }
        if let port {
            guard port >= 1024, port != TSAccess.localPort, port != UInt16(TSAccess.remotePort) else {
                throw PlatformError("Direct port must be between 1024 and 65535 (excluding 7443 and 17581).", status: 400)
            }
            next.port = port
        }
        if rotateToken || (next.enabled && next.token.isEmpty) {
            next.token = DirectNetworkConfig.generateToken()
        }
        return next
    }

    func updateDirect(
        enabled: Bool? = nil,
        port: UInt16? = nil,
        rotateToken: Bool = false,
        completion: @escaping @MainActor (Result<DirectNetworkConfig, Error>) -> Void
    ) {
        if directUpdating {
            directWaiters.append { [weak self] in
                guard let self else {
                    completion(.failure(PlatformError("Host unavailable.", status: 500)))
                    return
                }
                self.runUpdateDirect(enabled: enabled, port: port, rotateToken: rotateToken, completion: completion)
            }
            return
        }
        directUpdating = true
        runUpdateDirect(enabled: enabled, port: port, rotateToken: rotateToken, completion: completion)
    }

    private func finishDirectUpdate() {
        if directWaiters.isEmpty {
            directUpdating = false
        } else {
            let next = directWaiters.removeFirst()
            next()
        }
    }

    private func runUpdateDirect(
        enabled: Bool?,
        port: UInt16?,
        rotateToken: Bool,
        completion: @escaping @MainActor (Result<DirectNetworkConfig, Error>) -> Void
    ) {
        let next: DirectNetworkConfig
        do {
            next = try buildNextDirectConfig(enabled: enabled, port: port, rotateToken: rotateToken)
        } catch {
            directError = error.localizedDescription
            finishDirectUpdate()
            completion(.failure(error))
            return
        }
        let applySave: @MainActor (Error?) -> Void = { [weak self] changeError in
            guard let self else {
                completion(.failure(changeError ?? PlatformError("Host unavailable.", status: 500)))
                return
            }
            if let changeError {
                self.directError = changeError.localizedDescription
                self.finishDirectUpdate()
                completion(.failure(changeError))
                return
            }
            do {
                try SettingsStore.saveDirectNetwork(next)
                if !next.enabled || next.token != self.directConfig.token {
                    self.media.endDirectViewers()
                }
                self.directListening = next.enabled
                self.directConfig = next
                self.directError = nil
                self.finishDirectUpdate()
                completion(.success(next))
            } catch {
                let saveError = error
                let rollbackDone: @MainActor (Error?) -> Void = { [weak self] _ in
                    self?.directError = saveError.localizedDescription
                    self?.finishDirectUpdate()
                    completion(.failure(saveError))
                }
                if let onChanged = self.onDirectConfigChanged {
                    onChanged(self.directConfig, rollbackDone)
                } else {
                    rollbackDone(nil)
                }
            }
        }
        if let onChanged = onDirectConfigChanged {
            onChanged(next, applySave)
        } else {
            applySave(nil)
        }
    }

    func directStatusPayload(includeToken: Bool) -> [String: Any] {
        let ifaces = DirectNetwork.interfaces()
        let addresses = ifaces.map { iface -> [String: Any] in
            var row: [String: Any] = [
                "interface": iface.name,
                "address": iface.address,
                "label": iface.label,
                "url": DirectNetwork.baseURL(ip: iface.address, port: directConfig.port)
            ]
            if includeToken && !directConfig.token.isEmpty {
                row["shareUrl"] = DirectNetwork.shareURL(ip: iface.address, port: directConfig.port, token: directConfig.token)
                row["qrUrl"] = DirectNetwork.qrURL(ip: iface.address, port: directConfig.port, token: directConfig.token)
            }
            return row
        }
        var payload: [String: Any] = [
            "enabled": directConfig.enabled,
            "listening": directListening,
            "port": Int(directConfig.port),
            "addresses": addresses
        ]
        if let directError { payload["error"] = directError }
        if includeToken && !directConfig.token.isEmpty {
            payload["token"] = directConfig.token
            payload["urls"] = ifaces.map { DirectNetwork.shareURL(ip: $0.address, port: directConfig.port, token: directConfig.token) }
        }
        return payload
    }

    private static let supportedFrameRates = [30, 60, 90, 120]

    func isSameDeviceRequest(_ req: HostRequest) -> Bool {
        if req.local { return true }
        if req.direct { return false }
        return req.clientIP.map { access?.addresses.contains($0) == true } == true
    }

    private static func normalizeClientIP(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("["), value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast())
        }
        guard !value.isEmpty else { return nil }
        let lowered = value.lowercased()
        if lowered.hasPrefix("::ffff:") {
            let tail = String(lowered.dropFirst(7))
            let parts = tail.split(separator: ".")
            if parts.count == 4, parts.allSatisfy({ Int($0).map({ (0...255).contains($0) }) ?? false }) {
                return tail
            }
        }
        return lowered
    }

    private func authorizeSessionAccess(_ req: HostRequest, sessionID: String) throws {
        if req.local { return }
        let callerIP = Self.normalizeClientIP(req.clientIP)
        if media.sessionAccess(sessionID: sessionID, callerIP: callerIP, direct: req.direct) == .forbidden {
            throw PlatformError("Session access denied.", status: 403)
        }
    }

    private func verifyPairingIfPresent(_ req: HostRequest) throws {
        guard let deviceID = req.headers["x-tailremote-device-id"] else { return }
        guard pairing.ready else { throw PlatformError("主机配对身份暂不可用。", status: 503) }
        guard pairing.device(id: deviceID) != nil else {
            throw PlatformError("Trusted device proof has been revoked.", status: 401, code: "pairing_revoked")
        }
        guard let timestamp = req.headers["x-tailremote-device-timestamp"],
              let nonce = req.headers["x-tailremote-device-nonce"],
              let signature = req.headers["x-tailremote-device-signature"],
              pairing.verifyDigest(deviceID: deviceID, timestamp: timestamp, nonce: nonce, method: req.method,
                                   path: req.path + (req.queryString.isEmpty ? "" : "?" + req.queryString),
                                   bodyHash: SHA256.hash(data: req.body).map { String(format: "%02x", $0) }.joined(),
                                   signature: signature, consumeNonce: !req.direct) else {
            throw PlatformError("Trusted device proof is invalid or has been revoked.", status: 401)
        }
    }

    private func pairingDevicePayload(_ device: PairingDevice) -> [String: Any] {
        ["id": device.id, "name": device.name, "fingerprint": device.fingerprint,
         "publicKey": device.publicKey, "pairedAt": ISO8601DateFormatter().string(from: device.pairedAt)]
    }

    private func handlePairing(_ req: HostRequest) async throws -> Any {
        guard pairing.ready else { throw PlatformError("主机配对身份暂不可用。", status: 503) }
        if req.method == "GET" && req.path == "/api/pairing" {
            prunePendingPairings()
            var result: [String: Any] = [
                "supported": true,
                "hostPublicKey": pairing.publicKey,
                "hostFingerprint": pairing.fingerprint,
                "devices": pairing.devices.map(pairingDevicePayload)
            ]
            if req.local {
                result["pending"] = pendingPairings.values.map { pending in
                    ["id": pending.id, "deviceID": pending.deviceID, "name": pending.name,
                     "fingerprint": pending.fingerprint, "code": pending.code,
                     "expiresAt": ISO8601DateFormatter().string(from: pending.expiresAt)]
                }
            } else {
                let callerID = req.headers["x-tailremote-pairing-device-id"] ?? req.headers["x-tailremote-device-id"]
                if let callerID, let device = pairing.device(id: callerID) {
                    result["devices"] = [["id": device.id, "name": device.name,
                                          "fingerprint": device.fingerprint,
                                          "pairedAt": ISO8601DateFormatter().string(from: device.pairedAt)]]
                    result["trusted"] = true
                } else {
                    result["devices"] = []
                    result["trusted"] = false
                }
            }
            return result
        }
        if req.method == "POST" && req.path == "/api/pairing/request" {
            prunePendingPairings()
            let body = try JSONObject.decode(req.body)
            guard let deviceID = try JSONObject.optString(body, "deviceID"),
                  deviceID.range(of: "^[A-Za-z0-9_-]{8,128}$", options: .regularExpression) != nil,
                  let name = try JSONObject.optString(body, "name"), !name.isEmpty,
                  let publicKey = try JSONObject.optString(body, "publicKey"),
                  let keyData = Data(base64Encoded: publicKey), keyData.count == 32,
                  let commitment = try JSONObject.optString(body, "commitment"),
                  commitment.range(of: "^[0-9a-fA-F]{64}$", options: .regularExpression) != nil else {
                throw PlatformError("Invalid pairing device identity.", status: 400)
            }
            let replaced = pendingPairings.filter { $0.value.deviceID == deviceID }.map(\.key)
            pendingPairings = pendingPairings.filter { $0.value.deviceID != deviceID }
            for oldID in replaced {
                NotificationCenter.default.post(name: .tailRemotePairingChanged, object: self,
                                                userInfo: ["action": "replaced", "requestID": oldID])
            }
            if pendingPairings.count >= 5,
               let oldest = pendingPairings.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
                pendingPairings.removeValue(forKey: oldest)
            }
            let id = UUID().uuidString
            let safeName = String(name.unicodeScalars.filter {
                !CharacterSet.controlCharacters.contains($0) && $0.value != 0x202E
            }.prefix(80))
            let hostNonce = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            let pending = PendingPairing(id: id, deviceID: deviceID, name: safeName,
                                         publicKey: publicKey, fingerprint: PairingStore.fingerprint(keyData),
                                         commitment: commitment.lowercased(), hostNonce: hostNonce,
                                         revealed: false, code: "", expiresAt: Date().addingTimeInterval(300))
            pendingPairings[id] = pending
            return ["requestID": id, "deviceID": pending.deviceID, "name": pending.name,
                    "hostPublicKey": pairing.publicKey, "hostFingerprint": pairing.fingerprint,
                    "deviceFingerprint": pending.fingerprint,
                    "hostNonce": pending.hostNonce.base64EncodedString(),
                    "expiresAt": ISO8601DateFormatter().string(from: pending.expiresAt)]
        }
        let parts = req.path.split(separator: "/")
        guard parts.count == 4 else { throw PlatformError("Unknown pairing endpoint.", status: 404) }
        let requestID = String(parts[2])
        if req.method == "POST" && parts[3] == "reveal" {
            let body = try JSONObject.decode(req.body)
            let passcode = try JSONObject.optString(body, "passcode")
            let account = try JSONObject.optBool(body, "account")
            guard account != false, account == nil || passcode == nil else { throw PlatformError("Invalid account.", status: 400) }
            guard let nonceString = try JSONObject.optString(body, "nonce"),
                  let clientNonce = Data(base64Encoded: nonceString), clientNonce.count == 32,
                  let pending = pendingPairings[requestID] else {
                throw PlatformError("Pairing request expired.", status: 404)
            }
            guard !pending.revealed else {
                throw PlatformError("Pairing request was already revealed.", status: 409)
            }
            let expected = PairingStore.pairingCommitment(clientPublicKey: pending.publicKey, clientNonce: clientNonce)
            guard expected.caseInsensitiveCompare(pending.commitment) == .orderedSame else {
                pendingPairings.removeValue(forKey: requestID)
                NotificationCenter.default.post(name: .tailRemotePairingChanged, object: self,
                                                userInfo: ["action": "rejected", "requestID": requestID])
                throw PlatformError("Pairing commitment does not match.", status: 403)
            }
            let code = PairingStore.pairingCodeV2(hostPublicKey: pairing.publicKey,
                                                 clientPublicKey: pending.publicKey,
                                                 hostNonce: pending.hostNonce,
                                                 clientNonce: clientNonce)
            let revealed = PendingPairing(id: pending.id, deviceID: pending.deviceID, name: pending.name,
                                          publicKey: pending.publicKey, fingerprint: pending.fingerprint,
                                          commitment: pending.commitment, hostNonce: pending.hostNonce,
                                          revealed: true, code: code, expiresAt: pending.expiresAt)
            if passcode != nil || account != nil {
                pendingPairings.removeValue(forKey: requestID) // 先取下来：查账号要等，期间不能再用一次，也不能在本机被点允许
                var result: [String: Any] = ["requestID": requestID, "revealed": true]
                let refused: String?
                if let passcode { refused = refusal(passcode: passcode, req: req) } else { refused = await accountRefusal(req) }
                let reason = refused ?? remember(revealed, body: body)
                result["trusted"] = reason == nil
                if let reason { result["reason"] = reason }
                return result
            }
            pendingPairings[requestID] = revealed
            NotificationCenter.default.post(name: .tailRemotePairingPending, object: self,
                                            userInfo: ["requestID": requestID, "deviceID": revealed.deviceID,
                                                       "name": revealed.name, "fingerprint": revealed.fingerprint,
                                                       "expiresAt": revealed.expiresAt, "code": revealed.code])
            return ["requestID": requestID, "revealed": true]
        }
        if req.method == "POST" && parts[3] == "confirm" {
            guard req.local else { throw PlatformError("Pairing confirmation must be done on the host.", status: 403) }
            let body = try JSONObject.decode(req.body)
            let device = try confirmPairing(requestID: requestID, code: try JSONObject.optString(body, "code"))
            return ["ok": true, "device": pairingDevicePayload(device)]
        }
        if req.method == "DELETE" && parts[3] == "revoke" {
            guard req.local else { throw PlatformError("Device revocation must be done on the host.", status: 403) }
            guard pairing.device(id: requestID) != nil else { throw PlatformError("Trusted device not found.", status: 404) }
            guard revokePairing(deviceID: requestID) else { throw PlatformError("撤销失败，请检查钥匙串授权。", status: 503) }
            return ["ok": true, "revoked": requestID]
        }
        throw PlatformError("Unknown pairing endpoint.", status: 404)
    }

    @inline(never)
    private func handleSyncRoute(_ req: HostRequest) throws -> Any? {
        switch (req.method, req.path) {
        case ("GET", "/api/device"):
            var devicePayload: [String: Any] = [
                "service": "tailremote",
                "name": deviceName,
                "deviceType": Self.localDeviceType,
                "viewing": media.hasViewer(address: req.clientIP),
            ]
            if !req.direct {
                devicePayload["lan"] = WakeOnLAN.activeLANInterfaces().map(\.dictionary)
            }
            return devicePayload
        case ("GET", "/api/control-state"):
            return ["viewing": media.hasViewer(address: req.clientIP)]
        case ("POST", "/api/control-state"):
            media.endViewers(address: req.clientIP)
            return ["viewing": false]
        case ("POST", "/api/update/install"):
            guard AppUpdater.shared.installAvailableForRemote() else {
                throw PlatformError("No update available.", status: 409)
            }
            return ["update": AppUpdater.shared.remoteStatusPayload()]
        case ("DELETE", let p) where p.hasPrefix("/api/sessions/"):
            let sessionID = String(p.dropFirst("/api/sessions/".count))
            try authorizeSessionAccess(req, sessionID: sessionID)
            media.close(sessionID: sessionID)
            return [:] as [String: String]
        default:
            return nil
        }
    }

    @inline(never)
    private func buildStatusPayload(_ req: HostRequest, sessions: [[String: Any]]) -> [String: Any] {
        let permissions = PlatformPermissions.status()
        let localLANs = WakeOnLAN.activeLANInterfaces()
        var status: [String: Any] = [
            "name": deviceName,
            "platform": "macos",
            "url": access?.url.absoluteString as Any,
            "sameDevice": isSameDeviceRequest(req),
            "networkError": networkError as Any, "displayError": displayError as Any,
            "screenRecording": permissions["screen"] ?? false,
            "accessibility": permissions["control"] ?? false,
            "launchAtLogin": SMAppService.mainApp.status == .enabled,
            "connections": media.sessionCount, "sessions": sessions,
            "displays": displays.list(), "supportsTemporaryDisplay": true,
            "codecs": media.supportedCodecs, "localSettings": req.local,
            "inputFeatures": ["wheel-phase", "rotate", "smart-zoom", "gesture-binary", ClipboardImage.feature, RemoteInputSource.canToggle ? "input-source" : "caps-lock"] + (MicDriver.feature.map { [$0] } ?? []),
            "pairingSupported": pairing.ready,
            "pairingState": pairing.status,
            "update": AppUpdater.shared.remoteStatusPayload(),
            "direct": directStatusPayload(includeToken: req.local),
            "lan": localLANs.map(\.dictionary)
        ]
        if pairing.ready { status["pairingHostFingerprint"] = pairing.fingerprint }
        if pairing.ready && req.direct { status["pairingByPasscode"] = true }
        if pairing.ready && !req.direct && !req.local { status["pairingByAccount"] = true }
        if !req.direct {
            let wakeable = wakeablePeersPayload(localLANs: localLANs)
            if !wakeable.isEmpty { status["wakeablePeers"] = wakeable }
        }
        if let error = media.lastSessionError { status["lastSessionError"] = error }
        return status
    }

    @inline(never)
    private func handleWake(_ req: HostRequest) async throws -> Any {
        guard !req.direct else { throw PlatformError("Tailnet access required.", status: 403) }
        let body = try JSONObject.decode(req.body)
        let localName = deviceName
        if req.local, let peerQuery = try JSONObject.optString(body, "peer"), !peerQuery.isEmpty {
            let cached = WakeOnLAN.findCachedPeer(matching: peerQuery)
            let targetInterfaces = WakeOnLAN.resolveInterfaces(for: peerQuery, cached: cached)
            if !targetInterfaces.isEmpty {
                let localLANs = WakeOnLAN.activeLANInterfaces()
                let hasLocalMatch = targetInterfaces.contains {
                    WakeOnLAN.matchesSubnet(interfaces: localLANs, subnet: $0.subnet, ip: $0.ip)
                }
                let accessPeers = access?.peers
                let result: WakeResult = try await withCheckedThrowingContinuation { cont in
                    DispatchQueue.global(qos: .userInitiated).async {
                        let discovered = hasLocalMatch ? [] : ((try? PeerDiscovery.discoverSync(recent: [:], nodes: accessPeers)) ?? [])
                        cont.resume(with: Result {
                            try WakeOnLAN.wakeInterfaces(
                                targetInterfaces, onlinePeers: discovered, localDeviceName: localName, localLANs: localLANs
                            )
                        })
                    }
                }
                return ["ok": true, "mac": result.mac, "via": result.via, "relayed": result.relayed]
            } else if let mac = WakeOnLAN.normalizeMAC(peerQuery) {
                try WakeOnLAN.sendMagicPacket(mac: mac, broadcast: nil)
                return ["ok": true, "mac": mac, "via": localName, "relayed": false]
            } else {
                throw PlatformError("No cached MAC address found for '\(peerQuery)'.", status: 404)
            }
        }
        guard let rawMAC = body["mac"] as? String, let mac = WakeOnLAN.normalizeMAC(rawMAC) else {
            throw PlatformError("Invalid MAC address. Expected XX:XX:XX:XX:XX:XX.", status: 400)
        }
        try WakeOnLAN.sendMagicPacket(mac: mac, broadcast: try JSONObject.optString(body, "broadcast"))
        return ["ok": true, "mac": mac, "via": localName, "relayed": false]
    }

    @inline(never)
    private func parseDirectPost(_ req: HostRequest) throws -> (enabled: Bool?, port: UInt16?, rotateToken: Bool) {
        guard req.local else { throw PlatformError("Local access required.", status: 403) }
        let body = try JSONObject.decode(req.body)
        let enabled = try JSONObject.optBool(body, "enabled")
        let rotateToken = try JSONObject.optBool(body, "rotateToken") == true
        var portValue: UInt16?
        if let p = try JSONObject.optInt(body, "port") {
            guard (1024...65535).contains(p) else {
                throw PlatformError("Direct port must be between 1024 and 65535.", status: 400)
            }
            portValue = UInt16(p)
        }
        return (enabled, portValue, rotateToken)
    }

    private struct ParsedOffer {
        let sdp: String
        let display: CGDirectDisplayID
        let fps: Int
        let audio: Bool
        let maxBitrateMbps: Int?
        let showCursor: Bool
        let codec: String?
        let preferredCodec: String?
        let hevcLevel: Int?
        let maxCaptureSize: (width: Int, height: Int)?
        let trace: Bool
        let switchDirection: Bool
        let clientID: String?
        let controllerHost: String?
    }

    @inline(never)
    private func parseOffer(_ req: HostRequest) throws -> ParsedOffer {
        PlatformPower.wakeDisplay()
        let o = try JSONObject.decode(req.body)
        guard let sdp = o["sdp"] as? String,
              let displayID = o["displayID"] as? String,
              let fps = JSONObject.int(o, "fps"),
              let audio = JSONObject.bool(o, "audio") else {
            throw PlatformError("Invalid offer payload.", status: 400)
        }
        guard let display = displays.resolve(displayID) else {
            throw PlatformError("This display is unavailable.", status: 404)
        }
        guard Self.supportedFrameRates.contains(fps) else {
            throw PlatformError("Unsupported frame rate.", status: 400)
        }
        let maxBitrateMbps = try JSONObject.optInt(o, "maxBitrateMbps")
        let showCursor = try JSONObject.optBool(o, "showCursor") == true
        let codec = try JSONObject.optString(o, "codec")
        let preferredCodec = try JSONObject.optString(o, "preferredCodec")
        let hevcLevel = try JSONObject.optInt(o, "hevcLevel")
            .flatMap { CaptureLimits.hevcLevels.keys.contains($0) ? $0 : nil }
        let rawMaxWidth = try JSONObject.optInt(o, "maxWidth")
        let rawMaxHeight = try JSONObject.optInt(o, "maxHeight")
        let maxCaptureSize: (width: Int, height: Int)? =
            if let mw = rawMaxWidth, let mh = rawMaxHeight, mw > 0, mh > 0 {
                (width: max(320, mw), height: max(320, mh))
            } else {
                nil
            }
        let trace = try JSONObject.optBool(o, "trace") == true
        let switchDirection = (try JSONObject.optBool(o, "switchDirection") == true) && !req.direct
        let rawClientID = try JSONObject.optString(o, "clientId")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientID: String? = rawClientID.flatMap { $0.isEmpty ? nil : String($0.prefix(64)) }
        let controllerHost = try JSONObject.optString(o, "controllerHost").flatMap { (1...128).contains($0.count) ? $0 : nil }
        return ParsedOffer(
            sdp: sdp, display: display, fps: fps, audio: audio,
            maxBitrateMbps: maxBitrateMbps, showCursor: showCursor,
            codec: codec, preferredCodec: preferredCodec, hevcLevel: hevcLevel,
            maxCaptureSize: maxCaptureSize, trace: trace, switchDirection: switchDirection,
            clientID: clientID, controllerHost: controllerHost
        )
    }

    @inline(never)
    private func handleOffer(_ req: HostRequest) async throws -> Any {
        if req.direct {
            guard directConfig.enabled, req.directToken == directConfig.token else {
                throw PlatformError("Direct access has expired.", status: 401)
            }
        }
        guard !isSameDeviceRequest(req) else {
            throw PlatformError("This is your own Mac. Choose another desktop from the CC 远程 menu.", status: 409)
        }
        do {
            let parsed = try parseOffer(req)
            let virtual = parsed.display == displays.resolve("virtual")
            if virtual { pendingVirtualUsers += 1; updateTemporaryCleanup() }
            defer { if virtual { pendingVirtualUsers -= 1; updateTemporaryCleanup() } }
            if let controller = parsed.controllerHost, isViewingHost(controller) { throw ReverseControlActive() }
            let hostIPs: [String]
            let viewer: TSAccess.Node?
            if req.direct {
                guard let hostIP = DirectNetwork.resolveHostIP(hostHeader: req.hostHeader, clientIP: req.clientIP) else {
                    throw PlatformError("No active IPv4 interface available for Direct Network.", status: 500)
                }
                hostIPs = [hostIP]
                viewer = nil
            } else {
                let link: TSAccess.Link
                if let cached = try access?.cachedLink(from: req.clientIP) {
                    link = cached
                } else {
                    link = try await withCheckedThrowingContinuation { cont in
                        TSAccess.link(from: req.clientIP) { cont.resume(with: $0) }
                    }
                }
                hostIPs = link.hostIPs
                viewer = link.viewer
            }
            let result = try await media.answer(
                sdp: parsed.sdp, displayID: parsed.display, fps: parsed.fps,
                maxBitrateMbps: parsed.maxBitrateMbps, showCursor: parsed.showCursor,
                codec: parsed.codec, preferredCodec: parsed.preferredCodec, hevcLevel: parsed.hevcLevel,
                maxCaptureSize: parsed.maxCaptureSize, audio: parsed.audio,
                hostIPs: hostIPs, viewer: viewer, direct: req.direct,
                ownerClientIP: Self.normalizeClientIP(req.clientIP),
                switchDirection: parsed.switchDirection, clientID: parsed.clientID,
                pairingDeviceID: req.headers["x-tailremote-device-id"], trace: parsed.trace
            )
            if let controller = parsed.controllerHost { media.setControllerHost(controller, sessionID: result.sessionID) }
            let offerHash = SHA256.hash(data: Data(parsed.sdp.utf8)).map { String(format: "%02x", $0) }.joined()
            let answerHash = SHA256.hash(data: Data(result.sdp.utf8)).map { String(format: "%02x", $0) }.joined()
            let requestNonce = req.headers["x-tailremote-device-nonce"] ?? ""
            let signatureMessage = Data("cc-offer-answer-v1\n\(result.sessionID)\n\(offerHash)\n\(answerHash)\n\(requestNonce)".utf8)
            return OfferResponse(
                payload: ["sessionID": result.sessionID, "sdp": result.sdp],
                hostSignature: pairing.signHostIdentity(signatureMessage)
            )
        } catch {
            media.lastSessionError = error.localizedDescription
            throw error
        }
    }

    @inline(never)
    private func handleSessionPost(_ req: HostRequest) async throws -> Any {
        let parts = req.path.split(separator: "/")
        guard parts.count == 4 else { throw PlatformError("Unknown endpoint.", status: 404) }
        let sessionID = String(parts[2])
        let action = parts[3]
        guard action == "audio" || action == "stream" || action == "display" else {
            throw PlatformError("Unknown endpoint.", status: 404)
        }
        try authorizeSessionAccess(req, sessionID: sessionID)
        let body = try JSONObject.decode(req.body)
        if action == "audio" {
            guard let sdp = body["sdp"] as? String else {
                throw PlatformError("Invalid audio offer.", status: 400)
            }
            guard let answer = try await media.enableAudio(sessionID: sessionID, sdp: sdp) else {
                throw PlatformError("Session closed.", status: 404)
            }
            return ["sdp": answer]
        } else if action == "stream" || action == "display" {
            let targetDisplay: CGDirectDisplayID?
            if action == "display" {
                guard let requested = try JSONObject.optString(body, "displayId"),
                      let resolved = displays.resolve(requested) else {
                    throw PlatformError("Display not found.", status: 404)
                }
                targetDisplay = resolved
            } else {
                targetDisplay = nil
            }
            let maxBitrateMbps = try JSONObject.optInt(body, "maxBitrateMbps")
            let updateBitrate = try JSONObject.optBool(body, "updateBitrate") == true
            let fps = try JSONObject.optInt(body, "fps")
            let showCursor = try JSONObject.optBool(body, "showCursor")
            if let fps, !Self.supportedFrameRates.contains(fps) {
                throw PlatformError("Unsupported frame rate.", status: 400)
            }
            let ok: Bool
            if let targetDisplay {
                let virtual = targetDisplay == displays.resolve("virtual")
                if virtual { pendingVirtualUsers += 1; updateTemporaryCleanup() }
                defer {
                    if virtual { pendingVirtualUsers -= 1 }
                    updateTemporaryCleanup()
                }
                ok = try await media.switchDisplay(
                    sessionID: sessionID, displayID: targetDisplay,
                    maxBitrateMbps: maxBitrateMbps, updateBitrate: updateBitrate,
                    fps: fps, showCursor: showCursor
                )
            } else {
                ok = try await media.updateStream(
                    sessionID: sessionID, maxBitrateMbps: maxBitrateMbps,
                    updateBitrate: updateBitrate, fps: fps, showCursor: showCursor
                )
            }
            guard ok else { throw PlatformError("Session closed.", status: 404) }
            return [:] as [String: String]
        }
        throw PlatformError("Unknown endpoint.", status: 404)
    }

    @inline(never)
    private func handleDropTarget(_ req: HostRequest) async throws -> Any {
        let x: Double?, y: Double?, displayParam: String?
        if req.method == "POST" {
            let payload = try JSONObject.decode(req.body)
            x = JSONObject.double(payload, "x")
            y = JSONObject.double(payload, "y")
            displayParam = payload["display"] as? String
        } else {
            x = req.query["x"].flatMap(Double.init)
            y = req.query["y"].flatMap(Double.init)
            displayParam = req.query["display"]
        }
        guard let normX = x, let normY = y, normX.isFinite, normY.isFinite else {
            throw PlatformError("Supply finite x and y coordinates.", status: 400)
        }
        let displayID = displayParam.flatMap { displays.resolve($0) } ?? CGMainDisplayID()
        let probed = await dropProbe.probe(normX: normX, normY: normY, displayID: displayID)
        if probed.kind == "folder", let folderPath = probed.path {
            transfer.registerProbedFolder(folderPath)
        }
        return probed.jsonObject
    }

    @inline(never)
    private func handleClipboardPost(_ req: HostRequest) async throws -> Any {
        let payload = try JSONObject.decode(req.body)
        if let image = payload["image"] as? String {
            guard let data = Data(base64Encoded: image), ClipboardImage.write(data, to: transfer.pasteboard) else {
                throw PlatformError("Invalid clipboard image.", status: 400)
            }
            transfer.ignoreCurrentClipboard()
            return ["change": transfer.pasteboard.changeCount]
        }
        let html = payload["html"] as? String
        let text = payload["text"] as? String
        if html != nil || text != nil {
            try transfer.setClipboardContent(text: text, html: html)
            return ["change": transfer.pasteboard.changeCount]
        }
        guard let files = payload["files"] as? [String] else {
            throw PlatformError("Expected clipboard text, html, or files.", status: 400)
        }
        if payload["paste"] as? Bool == true,
           let normX = JSONObject.double(payload, "x"),
           let normY = JSONObject.double(payload, "y"),
           normX.isFinite, normY.isFinite {
            let resolved = try transfer.resolveClipboardFiles(files)
            let displayID = (payload["display"] as? String).flatMap { displays.resolve($0) } ?? CGMainDisplayID()
            let result = await nativeFileDrag.performDropWithFallback(
                urls: resolved.map(\.url),
                at: normX,
                normY: normY,
                displayID: displayID
            ) { [weak self] in
                guard let self else { return false }
                self.transfer.writeClipboardFiles(resolved)
                return await self.pasteAtAction(normX, normY, displayID)
            }
            if result.pending {
                return ["pasted": false, "dropped": false, "pending": true]
            }
            return ["pasted": result.pasted, "dropped": result.dropped]
        }
        try transfer.setClipboardFiles(files)
        return [:] as [String: String]
    }

    private var displayMutationsInFlight = 0
    var displayBusy: Bool { displayMutationsInFlight > 0 || pendingVirtualUsers > 0 }

    func removeVirtualDisplayLocally(revision: UInt64, canRemove: () -> Bool) async throws {
        try await runDisplayMutation {
            // 等待断开还原结束后再复核。旧确认框不能移除后来创建的同名屏幕。
            guard displayMutationsInFlight == 1, pendingVirtualUsers == 0,
                  displays.hasVirtualDisplay, displays.virtualRevision == revision,
                  media.sessionCount == 0, canRemove() else {
                throw PlatformError("Display state changed. Try again.", status: 409)
            }
            try displays.removeVirtual()
            temporaryCleanup?.cancel()
            temporaryCleanup = nil
        }
        displayError = nil
    }

    private func runDisplayMutation(_ body: () async throws -> Void) async throws {
        displayMutationsInFlight += 1
        defer { displayMutationsInFlight -= 1 }
        let hadPendingRestore = restoreTask != nil
        await waitForCancelledDisplayRestore()
        do {
            try await body()
        } catch {
            if hadPendingRestore && media.sessionCount == 0 && restoreTask == nil { scheduleDisplayRestore() }
            throw error
        }
    }

    @inline(never)
    private func handleDisplaysPost(_ req: HostRequest) async throws -> Any {
        let v = try JSONObject.decode(req.body)
        guard let width = JSONObject.int(v, "width"),
              let height = JSONObject.int(v, "height"),
              let hiDPI = JSONObject.bool(v, "hiDPI") else {
            throw PlatformError("Supply width, height and hiDPI.", status: 400)
        }
        _ = try PlatformDisplays.validatedVirtualLogicalSize(width: width, height: height, hiDPI: hiDPI)
        let refreshRate = try JSONObject.optInt(v, "refreshRate") ?? 60
        let temporary = req.path == "/api/displays/temporary"
        let resizeOnly = try temporary && JSONObject.optBool(v, "resizeOnly") == true
        try await runDisplayMutation {
            if resizeOnly && displays.temporaryVirtualID == nil {
                throw PlatformError("The temporary display has been removed.", status: 404)
            }
            if let id = displays.resolve("virtual"), pendingVirtualUsers > 0 || (temporary && displayInUse(id)) {
                throw PlatformError("The virtual display is in use.", status: 409)
            }
            pendingVirtualUsers += 1
            updateTemporaryCleanup()
            defer { pendingVirtualUsers -= 1; updateTemporaryCleanup(awaitingOffer: true) }
            try await displays.setVirtual(width: width, height: height, hiDPI: hiDPI, refreshRate: refreshRate, temporary: temporary)
        }
        displayError = nil
        guard let id = displays.resolve("virtual"), let row = displays.row(id) else {
            throw PlatformError("The virtual display is unavailable.", status: 500)
        }
        return row
    }

    @inline(never)
    private func handleDisplayDelete(_ req: HostRequest) async throws -> Any {
        let id = String(req.path.dropFirst("/api/displays/".count))
        guard displays.list().contains(where: { $0["isVirtual"] as? Bool == true && $0["id"] as? String == id }) else {
            throw PlatformError("Virtual display not found.", status: 404)
        }
        try await runDisplayMutation {
            guard let current = displays.resolve("virtual"), pendingVirtualUsers == 0, !displayInUse(current) else {
                throw PlatformError("The virtual display is in use.", status: 409)
            }
            try displays.removeVirtual()
        }
        return [:] as [String: String]
    }

    @inline(never)
    private func handleDisplayModePost(_ req: HostRequest) async throws -> Any {
        let path = req.path.split(separator: "/")
        guard path.count == 4, let id = displays.resolve(String(path[2])) else {
            throw PlatformError("This display is unavailable.", status: 404)
        }
        let mode = try JSONObject.decode(req.body)
        let isRestore = try JSONObject.optBool(mode, "restore") == true
        let refreshRate = try JSONObject.optInt(mode, "refreshRate")
        let target: (width: Int, height: Int, hiDPI: Bool)?
        if isRestore {
            target = nil
        } else if let width = try JSONObject.optInt(mode, "width"),
                  let height = try JSONObject.optInt(mode, "height"),
                  let hiDPI = try JSONObject.optBool(mode, "hiDPI") {
            guard width > 0, height > 0 else {
                throw PlatformError("The display size must be positive.", status: 400)
            }
            if id == displays.resolve("virtual") {
                _ = try PlatformDisplays.validatedVirtualLogicalSize(width: width, height: height, hiDPI: hiDPI)
            }
            target = (width, height, hiDPI)
        } else {
            throw PlatformError("Supply width, height and hiDPI, or request restore.", status: 400)
        }
        try await runDisplayMutation {
            let temporary = id == displays.temporaryVirtualID
            if temporary { pendingVirtualUsers += 1; updateTemporaryCleanup() }
            defer { if temporary { pendingVirtualUsers -= 1; updateTemporaryCleanup() } }
            if let target {
                try await displays.match(id, width: target.width, height: target.height, hiDPI: target.hiDPI, refreshRate: refreshRate)
            } else {
                try await displays.restoreMode(id)
            }
        }
        await media.refreshDisplayGeometry(displayID: id)
        guard let row = displays.row(id) else { throw PlatformError("This display is unavailable.", status: 404) }
        return row
    }

    func handle(_ req: HostRequest) async -> HostResponse {
        do {
            try verifyPairingIfPresent(req)
            if let syncPayload = try handleSyncRoute(req) {
                return try .json(syncPayload)
            }
            let response: Any
            switch (req.method, req.path) {
            case ("GET", "/api/status"):
                let sessions = await media.sessionSummaries()
                response = buildStatusPayload(req, sessions: sessions)
            case ("GET", "/api/pairing"), ("POST", "/api/pairing/request"):
                response = try await handlePairing(req)
            case ("POST", let p) where p.hasPrefix("/api/pairing/") && (p.hasSuffix("/confirm") || p.hasSuffix("/reveal")):
                response = try await handlePairing(req)
            case ("DELETE", let p) where p.hasPrefix("/api/pairing/") && p.hasSuffix("/revoke"):
                response = try await handlePairing(req)
            case ("POST", "/api/wake"):
                response = try await handleWake(req)
            case ("POST", "/api/update/check"):
                guard req.local else { throw PlatformError("Local access required.", status: 403) }
                let checkError: String? = await withCheckedContinuation { cont in
                    AppUpdater.shared.checkForUpdates(manual: true, showAlerts: false) { cont.resume(returning: $0) }
                }
                var payload: [String: Any] = ["ok": checkError == nil, "update": AppUpdater.shared.remoteStatusPayload()]
                if let checkError { payload["error"] = checkError }
                response = payload
            case ("POST", "/api/direct"):
                let parsed = try parseDirectPost(req)
                _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<DirectNetworkConfig, Error>) in
                    updateDirect(enabled: parsed.enabled, port: parsed.port, rotateToken: parsed.rotateToken) { cont.resume(with: $0) }
                }
                response = directStatusPayload(includeToken: true)
            case ("POST", "/api/offer"):
                response = try await handleOffer(req)
            case ("POST", let p) where p.hasPrefix("/api/sessions/"):
                response = try await handleSessionPost(req)
            case ("GET", let p) where p.hasPrefix("/api/sessions/") && p.hasSuffix("/stats"):
                let path = p.split(separator: "/")
                guard path.count == 4 else {
                    throw PlatformError("Session closed.", status: 404)
                }
                let sessionID = String(path[2])
                try authorizeSessionAccess(req, sessionID: sessionID)
                guard let stats = await media.stats(sessionID: sessionID, local: req.local) else {
                    throw PlatformError("Session closed.", status: 404)
                }
                response = stats
            case ("GET", "/api/drop-target"), ("POST", "/api/drop-target"):
                response = try await handleDropTarget(req)
            case ("POST", "/api/clipboard"):
                response = try await handleClipboardPost(req)
            case ("GET", "/api/clipboard") where req.query["image"] == nil:
                let (found, change) = await transfer.readClipboard { (PlatformTransfer.clipboardText($0), ClipboardImage.type(in: $0) != nil) }
                response = ["text": found?.0 ?? "", "image": found?.1 ?? false, "change": change] as [String: Any]
            case ("GET", "/api/clipboard"):
                let (found, change) = await transfer.readClipboard { ClipboardImage.source($0) }
                guard let source = found ?? nil,
                      let image = await Task.detached(operation: { ClipboardImage.encode(source) }).value else {
                    throw PlatformError("No clipboard image.", status: 404)
                }
                response = ["image": image.base64EncodedString(), "change": change]
            case ("POST", "/api/displays"), ("POST", "/api/displays/temporary"):
                response = try await handleDisplaysPost(req)
            case ("DELETE", let p) where p.hasPrefix("/api/displays/"):
                response = try await handleDisplayDelete(req)
            case ("POST", let p) where p.hasPrefix("/api/displays/") && p.hasSuffix("/mode"):
                response = try await handleDisplayModePost(req)
            default:
                throw PlatformError("Unknown endpoint.", status: 404)
            }
            if let offer = response as? OfferResponse {
                var headers: [String: String] = [:]
                if let signature = offer.hostSignature { headers["X-TailRemote-Host-Signature"] = signature }
                return try .json(offer.payload, extraHeaders: headers)
            }
            return try .json(response)
        } catch is ReverseControlActive {
            return .error("Another device is already controlling this host.", status: 409, code: "reverse-control")
        } catch let error as PlatformError {
            let blocked = error.status == 503 && !pairing.ready &&
                (req.path.hasPrefix("/api/pairing") || req.headers["x-tailremote-device-id"] != nil)
            return .error(error.localizedDescription, status: error.status, code: blocked ? "pairing_unavailable" : error.code)
        } catch {
            return .error(error.localizedDescription, status: 500)
        }
    }

    private func wakeablePeersPayload(localLANs: [LANInterface]) -> [[String: Any]] {
        guard !localLANs.isEmpty else { return [] }
        let cached = WakeOnLAN.loadCachedPeers()
        guard !cached.isEmpty else { return [] }
        let peersByID = Dictionary(uniqueKeysWithValues: (access?.peers ?? []).map { ($0.ID, $0) })
        return cached.values
            .compactMap { entry -> [String: Any]? in
                let node = peersByID[entry.id]
                guard node?.Online != true else { return nil }
                guard let matched = entry.lan.first(where: {
                    WakeOnLAN.matchesSubnet(interfaces: localLANs, subnet: $0.subnet, ip: $0.ip)
                }) else { return nil }
                var item: [String: Any] = [
                    "id": entry.id,
                    "name": entry.name,
                    "mac": matched.mac,
                    "broadcast": matched.broadcast,
                    "subnet": matched.subnet
                ]
                if let dt = entry.deviceType, !dt.isEmpty { item["deviceType"] = dt }
                if let rawLastSeen = node?.LastSeen, PeerDiscovery.parseRFC3339(rawLastSeen) != nil {
                    item["lastSeen"] = rawLastSeen
                }
                return item
            }
            .insertionSorted {
                let lhs = ($0["name"] as? String) ?? ""
                let rhs = ($1["name"] as? String) ?? ""
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
    }
}
