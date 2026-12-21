import XCTest
@testable import TailRemote

// 不创建屏幕遮罩、不注册热键、不采集桌面。
final class PrivacySessionTests: XCTestCase {
    func testDelayedRequestsCannotReopenOrEndAnotherRound() {
        var commands = PrivacyCommands()
        for invalid in ["privacy:on", "privacy:on:0", "privacy:on:01", "privacy:on:-1", "privacy:on:1:", "privacy:ping:1"] {
            XCTAssertNil(commands.accept(invalid))
        }
        XCTAssertEqual(commands.accept("privacy:off:1"), .off)
        XCTAssertNil(commands.accept("privacy:on:1"))
        XCTAssertEqual(commands.accept("privacy:on:2"), .on)
        XCTAssertNil(commands.accept("privacy:on:2"))
        XCTAssertEqual(commands.accept("privacy:on:3"), .on)
        XCTAssertNil(commands.accept("privacy:off:2"))
        XCTAssertNil(commands.accept("privacy:ping:2"))
        XCTAssertEqual(commands.accept("privacy:ping:3"), .ping)
        XCTAssertEqual(commands.accept("privacy:off:3"), .off)
        XCTAssertNil(commands.accept("privacy:ping:3"))
        XCTAssertNil(commands.accept("privacy:on:3"))
    }

    @MainActor
    func testRequiresPermissionSingleSessionAndFirstPicture() async {
        let privacy = PrivacySession()
        var messages: [String] = []
        for (allowed, ready, count) in [(false, true, 1), (true, false, 1), (true, true, 0), (true, true, 2)] {
            await privacy.start(id: "a", permitted: allowed, ready: ready, sessions: count,
                                prepare: { XCTFail("不应准备遮罩"); return [] }, exclude: { _ in },
                                reveal: { XCTFail("不应显示遮罩") }, cleanup: {}, report: { messages.append($0) })
        }
        XCTAssertNil(privacy.owner)
        XCTAssertEqual(messages, ["privacy:denied", "privacy:busy", "privacy:busy", "privacy:busy"])
    }

    @MainActor
    func testMissingShortcutOrFilterNeverShowsCurtain() async {
        let privacy = PrivacySession()
        var actions: [String] = []
        for failAt in 0...2 {
            await privacy.start(id: "a", permitted: true, ready: true, sessions: 1, prepare: {
                if failAt == 0 { throw CancellationError() }
                return failAt == 1 ? [] : [1, 2, 3]
            }, exclude: { ids in
                XCTAssertEqual(ids, [1, 2, 3])
                throw CancellationError()
            }, reveal: { XCTFail("排除未成功") }, cleanup: { actions.append("clear") }, report: { actions.append($0) })
            XCTAssertNil(privacy.owner)
        }
        XCTAssertEqual(actions, Array(repeating: ["clear", "privacy:failed"], count: 3).flatMap { $0 })
    }

    @MainActor
    func testStopDuringSetupCannotRevealLateCurtain() async {
        let privacy = PrivacySession()
        var clearCount = 0
        await privacy.start(id: "a", permitted: true, ready: true, sessions: 1, prepare: { [42] }, exclude: { _ in
            privacy.stop(id: "a")
            await Task.yield()
        }, reveal: { XCTFail("关闭后不得重新遮挡") }, cleanup: { clearCount += 1 }, report: { XCTAssertEqual($0, "privacy:off") })
        privacy.stop()
        XCTAssertEqual(clearCount, 1)
        XCTAssertNil(privacy.owner)
    }

    @MainActor
    func testOnlyOwnerCanRenewOrEndAndTimeoutRestores() async throws {
        let privacy = PrivacySession()
        privacy.lease = .milliseconds(40)
        var actions: [String] = []
        await privacy.start(id: "a", permitted: true, ready: true, sessions: 1, prepare: { [1, 2] },
                            exclude: { _ in actions.append("filter") }, reveal: { actions.append("show") },
                            cleanup: { actions.append("clear") }, report: { actions.append($0) })
        privacy.stop(id: "b")
        privacy.heartbeat(id: "b")
        XCTAssertTrue(privacy.active)
        XCTAssertEqual(actions, ["filter", "show", "privacy:on"])
        privacy.heartbeat(id: "a")
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertNil(privacy.owner)
        XCTAssertEqual(actions, ["filter", "show", "privacy:on", "privacy:on", "clear", "privacy:expired"])
    }
}
