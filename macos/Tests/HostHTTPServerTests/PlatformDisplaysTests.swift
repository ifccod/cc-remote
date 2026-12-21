import XCTest
@testable import TailRemote

final class PlatformDisplaysTests: SettingsIsolatedTestCase {
    @MainActor
    func testNormalizedVirtualLogicalSizeScalesPhoneRequestsToDesktopFloor() {
        let portraitAndroid = PlatformDisplays.normalizedVirtualLogicalSize(width: 420, height: 933, hiDPI: true)
        XCTAssertEqual(portraitAndroid?.width, 640)
        XCTAssertEqual(portraitAndroid?.height, 1422)

        let landscapeAndroid = PlatformDisplays.normalizedVirtualLogicalSize(width: 933, height: 420, hiDPI: true)
        XCTAssertEqual(landscapeAndroid?.width, 1332)
        XCTAssertEqual(landscapeAndroid?.height, 600)

        let portraitIPhone = PlatformDisplays.normalizedVirtualLogicalSize(width: 390, height: 844, hiDPI: true)
        XCTAssertEqual(portraitIPhone?.width, 640)
        XCTAssertEqual(portraitIPhone?.height, 1386)
    }

    @MainActor
    func testNormalizedVirtualLogicalSizePreservesDesktopAndRejectsOutOfRange() {
        let ipad = PlatformDisplays.normalizedVirtualLogicalSize(width: 1024, height: 1366, hiDPI: true)
        XCTAssertEqual(ipad?.width, 1024)
        XCTAssertEqual(ipad?.height, 1366)

        let mac = PlatformDisplays.normalizedVirtualLogicalSize(width: 1728, height: 1117, hiDPI: true)
        XCTAssertEqual(mac?.width, 1728)
        XCTAssertEqual(mac?.height, 1117)

        XCTAssertNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 0, height: 800, hiDPI: true))
        XCTAssertNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 5000, height: 1000, hiDPI: true))
        XCTAssertNotNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 5000, height: 1000, hiDPI: false))

        // Extreme narrow/wide requests whose proportional scaled size exceeds limit are rejected.
        XCTAssertNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 100, height: 1000, hiDPI: true))
        XCTAssertNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 1000, height: 100, hiDPI: true))
        XCTAssertEqual(PlatformDisplays.normalizedVirtualLogicalSize(width: 100, height: 1000, hiDPI: false)?.height, 6400)
        XCTAssertEqual(PlatformDisplays.normalizedVirtualLogicalSize(width: 1000, height: 100, hiDPI: false)?.width, 6000)
        XCTAssertNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 100, height: 1500, hiDPI: false))
        XCTAssertNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 1500, height: 100, hiDPI: false))
    }

    @MainActor
    private final class FakeVirtualDisplay {
        let id: CGDirectDisplayID = 0x7A11_0001
        var active = false
        var currentMode: PlatformDisplayMode?
        var appliedSpecs: [(width: Int, height: Int, hiDPI: Bool)] = []

        func attach(to displays: PlatformDisplays) {
            displays.virtualDisplayIDProvider = {
                self.active ? self.id : nil
            }
            displays.displayModeProvider = { displayID in
                (self.active && displayID == self.id) ? self.currentMode : nil
            }
            displays.applyVirtualHook = { width, height, hiDPI in
                let scale = hiDPI ? 2 : 1
                self.active = true
                self.currentMode = PlatformDisplayMode(
                    id: Int32(self.appliedSpecs.count + 1),
                    width: width,
                    height: height,
                    pixelWidth: width * scale,
                    pixelHeight: height * scale,
                    refreshRate: 60
                )
                self.appliedSpecs.append((width, height, hiDPI))
            }
            displays.removeVirtualHook = {
                self.active = false
                self.currentMode = nil
            }
        }
    }

    @MainActor
    private func makeTempDisplays() throws -> (PlatformDisplays, FakeVirtualDisplay, URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "tailremote-displays-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let settingsURL = dir.appending(path: "settings.json")
        let displays = PlatformDisplays(settingsURL: settingsURL)
        let fake = FakeVirtualDisplay()
        fake.attach(to: displays)
        return (displays, fake, settingsURL, dir)
    }

    @MainActor
    func testRestoreMatchedModesRestoresVirtualDisplayAndPreservesBaseline() async throws {
        let (displays, fake, settingsURL, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = fake

        try await displays.setVirtual(width: 1920, height: 1080, hiDPI: false)
        let id = try XCTUnwrap(displays.resolve("virtual"))

        try await displays.match(id, width: 1180, height: 820, hiDPI: true)
        let matchedRow = try XCTUnwrap(displays.row(id))
        XCTAssertEqual(matchedRow["width"] as? Int, 1180)
        XCTAssertEqual(matchedRow["height"] as? Int, 820)
        XCTAssertEqual(matchedRow["canRestore"] as? Bool, true)

        // Baseline virtualDisplay in settings.json must remain 1920x1080 while matched.
        let savedAfterMatch = SettingsStore.readDictionary(from: settingsURL)
        let savedVirtual = try XCTUnwrap(savedAfterMatch["virtualDisplay"] as? [String: Any])
        XCTAssertEqual(JSONObject.int(savedVirtual, "width"), 1920)
        XCTAssertEqual(JSONObject.int(savedVirtual, "height"), 1080)
        XCTAssertEqual(JSONObject.bool(savedVirtual, "hiDPI"), false)
        XCTAssertNotNil((savedAfterMatch["originalModes"] as? [String: Any])?["virtual"])
        XCTAssertNotNil((savedAfterMatch["appliedModes"] as? [String: Any])?["virtual"])

        // A second match in the same session keeps the initial 1920x1080 original and updates applied.
        try await displays.match(id, width: 1024, height: 768, hiDPI: true)
        await displays.restoreMatchedModes()

        let restoredRow = try XCTUnwrap(displays.row(id))
        XCTAssertEqual(restoredRow["width"] as? Int, 1920)
        XCTAssertEqual(restoredRow["height"] as? Int, 1080)
        XCTAssertEqual(restoredRow["pixelWidth"] as? Int, 1920)
        XCTAssertEqual(restoredRow["canRestore"] as? Bool, false)

        let savedAfterRestore = SettingsStore.readDictionary(from: settingsURL)
        XCTAssertNil((savedAfterRestore["originalModes"] as? [String: Any])?["virtual"])
        XCTAssertNil((savedAfterRestore["appliedModes"] as? [String: Any])?["virtual"])
    }

    @MainActor
    func testRestoreMatchedModesPreservesSubsequentLocalChange() async throws {
        let (displays, fake, settingsURL, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }

        try await displays.setVirtual(width: 1920, height: 1080, hiDPI: false)
        let id = try XCTUnwrap(displays.resolve("virtual"))
        try await displays.match(id, width: 1180, height: 820, hiDPI: true)

        // Simulate a local user changing the virtual display in System Settings.
        fake.currentMode = PlatformDisplayMode(id: 99, width: 1600, height: 900, pixelWidth: 1600, pixelHeight: 900, refreshRate: 60)

        await displays.restoreMatchedModes()

        let row = try XCTUnwrap(displays.row(id))
        XCTAssertEqual(row["width"] as? Int, 1600)
        XCTAssertEqual(row["height"] as? Int, 900)
        let saved = SettingsStore.readDictionary(from: settingsURL)
        XCTAssertNil((saved["originalModes"] as? [String: Any])?["virtual"])
        XCTAssertNil((saved["appliedModes"] as? [String: Any])?["virtual"])
    }

    @MainActor
    func testRestoreMatchedModesKeepsRemovedVirtualDisplayRemoved() async throws {
        let (displays, fake, _, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }

        try await displays.setVirtual(width: 1920, height: 1080, hiDPI: false)
        let id = try XCTUnwrap(displays.resolve("virtual"))
        try await displays.match(id, width: 1180, height: 820, hiDPI: true)
        try displays.removeVirtual()
        let appliesBefore = fake.appliedSpecs.count

        await displays.restoreMatchedModes()
        XCTAssertNil(displays.resolve("virtual"))
        XCTAssertEqual(fake.appliedSpecs.count, appliesBefore)
    }

    @MainActor
    func testVirtualActivationRetriesOnlyDuringRestore() async throws {
        let (displays, fake, settingsURL, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await displays.setVirtual(width: 1440, height: 900, hiDPI: true)
        let saved = try Data(contentsOf: settingsURL)
        fake.active = false
        let apply = try XCTUnwrap(displays.applyVirtualHook)
        var calls = 0
        displays.applyVirtualHook = { width, height, retina in
            calls += 1
            guard calls == 2 else { throw PlatformError.virtualActivationFailed }
            try await apply(width, height, retina)
        }
        try await displays.restoreVirtual()
        XCTAssertEqual(calls, 2)
        XCTAssertNil(displays.virtualModeError)
        XCTAssertEqual(fake.currentMode?.pixelWidth, 2880)
        fake.active = false
        do {
            try await displays.setVirtual(width: 1024, height: 768, hiDPI: false)
            XCTFail("手动配置失败应立即报错")
        } catch let error as PlatformError { XCTAssertEqual(error, .virtualActivationFailed) }
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(try Data(contentsOf: settingsURL), saved)
    }

    @MainActor
    func testRemovingVirtualDuringRetryDoesNotRecreateIt() async throws {
        let (displays, fake, _, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await displays.setVirtual(width: 1440, height: 900, hiDPI: true)
        fake.active = false
        var calls = 0
        var removal: Task<Void, Error>?
        displays.applyVirtualHook = { [weak displays] _, _, _ in
            calls += 1
            removal = Task { @MainActor in try displays?.removeVirtual() }
            throw PlatformError.virtualActivationFailed
        }
        try await displays.restoreVirtual()
        try await removal?.value
        XCTAssertEqual(calls, 1)
        XCTAssertNil(displays.resolve("virtual"))
        XCTAssertNil(displays.virtualModeError)
    }

    @MainActor
    func testPersistentVirtualActivationFailureStopsAfterThreeAttempts() async throws {
        let (displays, fake, settingsURL, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await displays.setVirtual(width: 1440, height: 900, hiDPI: true)
        let saved = try Data(contentsOf: settingsURL)
        fake.active = false
        var calls = 0
        displays.applyVirtualHook = { _, _, _ in
            calls += 1
            throw PlatformError.virtualActivationFailed
        }
        do {
            try await displays.restoreVirtual()
            XCTFail("重试耗尽后应保留激活错误")
        } catch let error as PlatformError { XCTAssertEqual(error, .virtualActivationFailed) }
        XCTAssertEqual(calls, 3)
        do {
            try await displays.restoreVirtual(canRetry: { false })
            XCTFail("已有会话时不应继续重试或吞掉首次错误")
        } catch let error as PlatformError { XCTAssertEqual(error, .virtualActivationFailed) }
        XCTAssertEqual(calls, 4)
        XCTAssertNotNil(displays.virtualModeError)
        XCTAssertEqual(try Data(contentsOf: settingsURL), saved)
    }

    @MainActor
    func testRestoreVirtualRepairsActiveOneTimesVirtualDisplay() async throws {
        let (displays, fake, _, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }

        try await displays.setVirtual(width: 1710, height: 1074, hiDPI: true)
        let appliesBeforeWake = fake.appliedSpecs.count
        // Simulate WindowServer restoring the logical mode while losing HiDPI.
        fake.currentMode = PlatformDisplayMode(
            id: 99, width: 1710, height: 1074,
            pixelWidth: 1710, pixelHeight: 1074, refreshRate: 60
        )

        try await displays.restoreVirtual()

        XCTAssertGreaterThan(fake.appliedSpecs.count, appliesBeforeWake)
        let repaired = try XCTUnwrap(displays.row(try XCTUnwrap(displays.resolve("virtual"))))
        XCTAssertEqual(repaired["width"] as? Int, 1710)
        XCTAssertEqual(repaired["height"] as? Int, 1074)
        XCTAssertEqual(repaired["pixelWidth"] as? Int, 3420)
        XCTAssertEqual(repaired["pixelHeight"] as? Int, 2148)
        XCTAssertEqual(repaired["modeStatus"] as? String, "ok")
    }

    @MainActor
    func testWakePreservesSessionMatchUntilDisconnect() async throws {
        let (displays, fake, _, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await displays.setVirtual(width: 1920, height: 1080, hiDPI: false)
        let id = try XCTUnwrap(displays.resolve("virtual"))
        try await displays.match(id, width: 1180, height: 820, hiDPI: true)
        let before = fake.appliedSpecs.count
        try await displays.restoreVirtual(canRetry: { false })
        XCTAssertEqual(fake.appliedSpecs.count, before)
        XCTAssertEqual(fake.currentMode?.pixelWidth, 2360)
        XCTAssertEqual(displays.row(id)?["canRestore"] as? Bool, true)
        await displays.restoreMatchedModes()
        XCTAssertEqual(fake.currentMode?.pixelWidth, 1920)
        XCTAssertEqual(displays.row(id)?["canRestore"] as? Bool, false)
    }

    @MainActor
    func testWakeRetriesTransientModeDriftOnlyWhileIdle() async throws {
        let (displays, fake, _, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await displays.setVirtual(width: 1710, height: 1074, hiDPI: true)
        let apply = try XCTUnwrap(displays.applyVirtualHook)
        for failure in [nil, PlatformError.virtualActivationFailed, .virtualModeActivationFailed] {
            fake.currentMode = PlatformDisplayMode(id: 99, width: 1710, height: 1074,
                                                  pixelWidth: 1710, pixelHeight: 1074, refreshRate: 60)
            var calls = 0
            displays.applyVirtualHook = { width, height, retina in
                calls += 1
                if calls == 1 {
                    if let failure { throw failure }
                    return // WindowServer 仍然给出 1x 模式。
                }
                try await apply(width, height, retina)
            }
            try await displays.restoreVirtual()
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(fake.currentMode?.pixelWidth, 3420)
            XCTAssertNil(displays.virtualModeError)
        }
        fake.currentMode = PlatformDisplayMode(id: 99, width: 1710, height: 1074,
                                              pixelWidth: 1710, pixelHeight: 1074, refreshRate: 60)
        var checks = 0
        displays.applyVirtualHook = { _, _, _ in throw PlatformError.virtualActivationFailed }
        do {
            try await displays.restoreVirtual { checks += 1; return checks == 1 }
            XCTFail("等待中新增会话时应停止重试")
        } catch let error as PlatformError { XCTAssertEqual(error, .virtualActivationFailed) }
        XCTAssertEqual(checks, 2)
    }

    @MainActor
    func testTemporaryDisplayIsNeverSavedOrRecreatedByResize() async throws {
        let (displays, fake, url, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = HostController(displays: displays)
        host.temporaryOfferTimeout = .milliseconds(50)
        let original = Data(#"{"keep":true}"#.utf8)
        try original.write(to: url)
        func post(resizeOnly: Bool) async throws -> Int {
            let body = try JSONSerialization.data(withJSONObject: ["width": 1180, "height": 820, "hiDPI": true, "resizeOnly": resizeOnly] as [String: Any])
            let response = await host.handle(HostRequest(method: "POST", path: "/api/displays/temporary", body: body,
                local: true, direct: false, directToken: nil, clientIP: nil, hostHeader: "localhost"))
            return response.status
        }
        let create = try await post(resizeOnly: false)
        XCTAssertEqual(create, 200)
        XCTAssertEqual(displays.row(fake.id)?["temporary"] as? Bool, true)
        let resize = try await post(resizeOnly: true)
        XCTAssertEqual(resize, 200)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(displays.resolve("virtual"))
        let late = try await post(resizeOnly: true)
        XCTAssertEqual(late, 404)
        try await displays.restoreVirtual()
        XCTAssertNil(displays.resolve("virtual"))
        XCTAssertEqual(try Data(contentsOf: url), original)
        try await displays.setVirtual(width: 1920, height: 1080, hiDPI: false)
        let saved = try Data(contentsOf: url)
        let refused = try await post(resizeOnly: false)
        XCTAssertEqual(refused, 409)
        XCTAssertEqual(fake.currentMode?.pixelWidth, 1920)
        XCTAssertEqual(try Data(contentsOf: url), saved)
    }

    @MainActor
    func testTemporaryDisplayWaitsForLastViewerAndSurvivesReconnect() async throws {
        let (displays, fake, _, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = HostController(displays: displays)
        host.displayRestoreDelay = .milliseconds(50)
        try await displays.setVirtual(width: 1280, height: 720, hiDPI: true, temporary: true)
        var viewers = 2
        host.displayInUse = { $0 == fake.id && viewers > 0 }
        func change(_ count: Int) {
            viewers = count
            host.media.onSessionCountChanged?(count + 1) // 另有一路物理屏。
        }
        change(2)
        change(1)
        let response = await host.handle(HostRequest(method: "DELETE", path: "/api/displays/virtual", body: Data(),
            local: true, direct: false, directToken: nil, clientIP: nil, hostHeader: "localhost"))
        XCTAssertEqual(response.status, 409)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(displays.temporaryVirtualID, fake.id)
        change(0)
        change(1)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(displays.temporaryVirtualID, fake.id)
        change(0)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(displays.resolve("virtual"))
    }

    @MainActor
    func testLocalRemovalRechecksSessionAndDisplayBeforeDeleting() async throws {
        let (displays, fake, url, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = HostController(displays: displays)
        try await displays.setVirtual(width: 1440, height: 900, hiDPI: true)
        let old = displays.virtualRevision
        try displays.removeVirtual()
        try await displays.setVirtual(width: 1920, height: 1080, hiDPI: false)
        let current = displays.virtualRevision
        let saved = try Data(contentsOf: url)
        for (revision, allowed) in [(old, true), (current, false)] {
            do {
                try await host.removeVirtualDisplayLocally(revision: revision) { allowed }
                XCTFail("屏幕已替换或新会话已接入，不应继续移除")
            } catch let error as PlatformError { XCTAssertEqual(error.status, 409) }
            XCTAssertEqual(fake.currentMode?.pixelWidth, 1920)
            XCTAssertEqual(try Data(contentsOf: url), saved)
            XCTAssertEqual(host.displayBusy, false)
        }
        try await host.removeVirtualDisplayLocally(revision: current) { true }
        XCTAssertEqual(displays.hasVirtualDisplay, false)
        try await displays.restoreVirtual()
        XCTAssertNil(displays.resolve("virtual"))
        XCTAssertNil(SettingsStore.readDictionary(from: url)["virtualDisplay"])
    }

    @MainActor
    func testLocalRemovalCanClearSavedDisplayAfterActivationFailure() async throws {
        let (displays, fake, _, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = HostController(displays: displays)
        try await displays.setVirtual(width: 1440, height: 900, hiDPI: true)
        fake.active = false
        displays.applyVirtualHook = { _, _, _ in throw PlatformError.virtualActivationFailed }
        do {
            try await displays.restoreVirtual(canRetry: { false })
            XCTFail("应报告激活失败")
        } catch let error as PlatformError { XCTAssertEqual(error, .virtualActivationFailed) }
        XCTAssertTrue(displays.hasVirtualDisplay)
        try await host.removeVirtualDisplayLocally(revision: displays.virtualRevision) { true }
        XCTAssertNil(displays.virtualModeError)
        try await displays.restoreVirtual()
        XCTAssertEqual(displays.hasVirtualDisplay, false)
    }

    @MainActor
    func testHostControllerScheduleDisplayRestoreAndCancellation() async throws {
        let (displays, fake, _, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = fake

        let host = HostController(displays: displays)
        host.displayRestoreDelay = .milliseconds(100)

        try await displays.setVirtual(width: 1920, height: 1080, hiDPI: false)
        let id = try XCTUnwrap(displays.resolve("virtual"))
        try await displays.match(id, width: 1180, height: 820, hiDPI: true)

        // Schedule restore, then send a new /mode request before the grace period elapses.
        host.scheduleDisplayRestore()
        let modeBody = try JSONSerialization.data(withJSONObject: ["width": 1024, "height": 768, "hiDPI": true])
        let modeReq = HostRequest(
            method: "POST",
            path: "/api/displays/virtual/mode",
            body: modeBody,
            local: true,
            direct: false,
            directToken: nil,
            clientIP: nil,
            hostHeader: "127.0.0.1:17581"
        )
        let resp = await host.handle(modeReq)
        XCTAssertEqual(resp.status, 200)

        try await Task.sleep(for: .milliseconds(200))
        let rowAfterCancel = try XCTUnwrap(displays.row(id))
        XCTAssertEqual(rowAfterCancel["width"] as? Int, 1024)
        XCTAssertEqual(rowAfterCancel["height"] as? Int, 768)

        // Now allow the restore timer to fire with 0 sessions and assert restoration to 1920x1080.
        host.scheduleDisplayRestore()
        try await Task.sleep(for: .milliseconds(250))
        let rowAfterRestore = try XCTUnwrap(displays.row(id))
        XCTAssertEqual(rowAfterRestore["width"] as? Int, 1920)
        XCTAssertEqual(rowAfterRestore["height"] as? Int, 1080)
    }

    @MainActor
    func testRejectedDisplayRequestPreservesPendingRestore() async throws {
        let (displays, _, _, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }

        let host = HostController(displays: displays)
        host.displayRestoreDelay = .milliseconds(120)

        try await displays.setVirtual(width: 1920, height: 1080, hiDPI: false)
        let id = try XCTUnwrap(displays.resolve("virtual"))
        try await displays.match(id, width: 1180, height: 820, hiDPI: true)

        host.scheduleDisplayRestore()
        // Send an invalid /mode request (missing fields) and an out-of-range request while restore is pending.
        let badBody = try JSONSerialization.data(withJSONObject: ["width": 1024])
        let badReq = HostRequest(
            method: "POST",
            path: "/api/displays/virtual/mode",
            body: badBody,
            local: true,
            direct: false,
            directToken: nil,
            clientIP: nil,
            hostHeader: "127.0.0.1:17581"
        )
        let badResp = await host.handle(badReq)
        XCTAssertEqual(badResp.status, 400)

        let oobBody = try JSONSerialization.data(withJSONObject: ["width": 9999, "height": 9999, "hiDPI": true])
        let oobReq = HostRequest(
            method: "POST",
            path: "/api/displays",
            body: oobBody,
            local: true,
            direct: false,
            directToken: nil,
            clientIP: nil,
            hostHeader: "127.0.0.1:17581"
        )
        let oobResp = await host.handle(oobReq)
        XCTAssertEqual(oobResp.status, 400)

        // Pending restore must still fire and return to 1920x1080.
        try await Task.sleep(for: .milliseconds(250))
        let restored = try XCTUnwrap(displays.row(id))
        XCTAssertEqual(restored["width"] as? Int, 1920)
        XCTAssertEqual(restored["height"] as? Int, 1080)
    }

    @MainActor
    func testConcurrentModeRequestWaitsForInFlightRestoreInsteadOf409() async throws {
        let (displays, fake, _, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }

        let host = HostController(displays: displays)
        host.displayRestoreDelay = .milliseconds(20)

        try await displays.setVirtual(width: 1920, height: 1080, hiDPI: false)
        let id = try XCTUnwrap(displays.resolve("virtual"))
        try await displays.match(id, width: 1180, height: 820, hiDPI: true)

        var restoreEntered: CheckedContinuation<Void, Never>?
        var restoreRelease: CheckedContinuation<Void, Never>?
        let baseHook = try XCTUnwrap(displays.applyVirtualHook)
        displays.applyVirtualHook = { width, height, hiDPI in
            if width == 1920 && height == 1080 {
                restoreEntered?.resume()
                restoreEntered = nil
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    restoreRelease = cont
                }
            }
            try await baseHook(width, height, hiDPI)
        }

        let entered = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                restoreEntered = cont
            }
        }
        host.scheduleDisplayRestore()
        await entered.value

        // Restore is now suspended inside applyVirtual with configuringVirtual == true.
        let modeBody = try JSONSerialization.data(withJSONObject: ["width": 1024, "height": 768, "hiDPI": true])
        let modeReq = HostRequest(
            method: "POST",
            path: "/api/displays/virtual/mode",
            body: modeBody,
            local: true,
            direct: false,
            directToken: nil,
            clientIP: nil,
            hostHeader: "127.0.0.1:17581"
        )
        let modeTask = Task { @MainActor in
            await host.handle(modeReq)
        }
        await Task.yield()
        restoreRelease?.resume()
        restoreRelease = nil

        let resp = await modeTask.value
        XCTAssertEqual(resp.status, 200)
        let row = try XCTUnwrap(displays.row(id))
        XCTAssertEqual(row["width"] as? Int, 1024)
        XCTAssertEqual(row["height"] as? Int, 768)
        _ = fake
    }

    @MainActor
    func testMatchNormalizesVirtualDisplayDimensions() async throws {
        let (displays, fake, _, dir) = try makeTempDisplays()
        defer { try? FileManager.default.removeItem(at: dir) }

        try await displays.setVirtual(width: 1920, height: 1080, hiDPI: false)
        let id = try XCTUnwrap(displays.resolve("virtual"))

        try await displays.match(id, width: 393, height: 852, hiDPI: true)
        let portrait = try XCTUnwrap(displays.row(id))
        XCTAssertEqual(portrait["width"] as? Int, 640)
        XCTAssertEqual(portrait["height"] as? Int, 1388)
        XCTAssertEqual(portrait["pixelWidth"] as? Int, 1280)
        XCTAssertEqual(portrait["pixelHeight"] as? Int, 2776)

        // Repeating the same small request short-circuits once already at the normalized size.
        let appliesBeforeNoop = fake.appliedSpecs.count
        try await displays.match(id, width: 393, height: 852, hiDPI: true)
        XCTAssertEqual(fake.appliedSpecs.count, appliesBeforeNoop)

        // Landscape phone request also scales up to the 640x600 floor.
        try await displays.match(id, width: 852, height: 393, hiDPI: true)
        let landscape = try XCTUnwrap(displays.row(id))
        XCTAssertEqual(landscape["width"] as? Int, 1300)
        XCTAssertEqual(landscape["height"] as? Int, 600)

        // Out-of-range dimensions are rejected with HTTP 400.
        do {
            try await displays.match(id, width: 5000, height: 1000, hiDPI: true)
            XCTFail("Expected out-of-range match to throw")
        } catch let error as PlatformError {
            XCTAssertEqual(error.status, 400)
        }
    }
}
