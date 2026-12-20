import Foundation
import Security
import XCTest
import os
@testable import TailRemote

final class PairingStorageTests: SettingsIsolatedTestCase {
    private let device = PairingDevice(id: "test-device", name: "测试设备", publicKey: "", fingerprint: "", pairedAt: Date())

    @MainActor func testFailedReadAndDuplicateNeverOverwriteIdentity() async {
        for status in [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed, errSecSuccess, errSecItemNotFound] {
            let added = OSAllocatedUnfairLock(initialState: 0)
            let store = PairingStore(storage: .init(read: { (status, Data("broken".utf8)) }, add: { _ in
                added.withLock { $0 += 1 }
                return errSecDuplicateItem
            }, update: { _ in XCTFail("读取失败后不得覆盖身份"); return errSecAuthFailed }))
            await store.load()
            XCTAssertEqual(store.status, "unavailable")
            XCTAssertTrue(store.publicKey.isEmpty && store.fingerprint.isEmpty)
            XCTAssertNil(store.signHostIdentity(Data()))
            XCTAssertFalse(store.add(device))
            XCTAssertFalse(store.revoke(id: device.id))
            XCTAssertEqual(added.withLock { $0 }, status == errSecItemNotFound ? 1 : 0)
        }
    }

    @MainActor func testRetryAndPersistenceKeepOriginalIdentity() async {
        let bytes = OSAllocatedUnfairLock(initialState: Data?.none)
        let first = PairingStore(storage: .init(read: { (errSecItemNotFound, nil) }, add: { data in
            bytes.withLock { $0 = data }; return errSecSuccess
        }, update: { data in bytes.withLock { $0 = data }; return errSecSuccess }))
        await first.load()
        XCTAssertTrue(first.ready)
        let original = first.fingerprint
        XCTAssertTrue(first.add(device))
        let locked = OSAllocatedUnfairLock(initialState: true)
        let restored = PairingStore(storage: .init(read: {
            locked.withLock { $0 } ? (errSecInteractionNotAllowed, nil) : (errSecSuccess, bytes.withLock { $0 })
        }, add: { _ in XCTFail("已有身份不应新建"); return errSecDuplicateItem }, update: { _ in errSecAuthFailed }))
        await restored.load()
        XCTAssertFalse(restored.ready)
        locked.withLock { $0 = false }
        await restored.load()
        XCTAssertEqual(restored.fingerprint, original)
        XCTAssertFalse(restored.revoke(id: device.id))
        XCTAssertEqual(restored.devices.map(\.id), [device.id])
        XCTAssertFalse(restored.add(PairingDevice(id: "other", name: "其他", publicKey: "", fingerprint: "", pairedAt: Date())))
        XCTAssertEqual(restored.devices.map(\.id), [device.id])
    }

    @MainActor func testStatusDoesNotWaitForKeychainApproval() async throws {
        let gate = DispatchSemaphore(value: 0)
        let store = PairingStore(storage: .init(read: {
            _ = gate.wait(timeout: .now() + 5)
            return (errSecUserCanceled, nil)
        }, add: { _ in XCTFail(); return errSecAuthFailed }, update: { _ in XCTFail(); return errSecAuthFailed }))
        let host = HostController(pairing: store)
        let loading = Task { await store.load() }
        defer { gate.signal() }
        let deadline = ContinuousClock.now + .seconds(2)
        while !store.loading && ContinuousClock.now < deadline { await Task.yield() }
        guard store.loading else { return XCTFail("等待授权时主线程无法响应") }
        func request(_ path: String, signed: Bool = false) -> HostRequest {
            HostRequest(method: "GET", path: path, body: Data(), local: true, direct: false, directToken: nil,
                        clientIP: nil, hostHeader: nil, headers: signed ? ["x-tailremote-device-id": "test-device"] : [:])
        }
        let response = await host.handle(request("/api/status"))
        XCTAssertEqual(response.status, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual(json["pairingState"] as? String, "loading")
        XCTAssertNil(json["pairingHostFingerprint"])
        XCTAssertEqual(json["pairingSupported"] as? Bool, false)
        let signed = await host.handle(request("/api/status", signed: true))
        XCTAssertEqual(signed.status, 503)
        let error = try XCTUnwrap(JSONSerialization.jsonObject(with: signed.body) as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "pairing_unavailable")
        let pairing = await host.handle(request("/api/pairing"))
        XCTAssertEqual(pairing.status, 503)
        gate.signal()
        await loading.value
        XCTAssertEqual(store.status, "unavailable")
    }
}
