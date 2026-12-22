import CoreGraphics
import XCTest
@testable import TailRemote

final class WindowFollowTests: XCTestCase {
    private let displays: [(id: CGDirectDisplayID, bounds: CGRect)] = [
        (1, CGRect(x: 0, y: 0, width: 1440, height: 900)),
        (2, CGRect(x: 1440, y: 0, width: 1920, height: 1080)),
        (3, CGRect(x: -1920, y: 0, width: 1920, height: 1080)),
    ]
    private let here = CGRect(x: 100, y: 100, width: 800, height: 600)
    private let right = CGRect(x: 1600, y: 100, width: 800, height: 600)
    private let left = CGRect(x: -1500, y: 100, width: 800, height: 600)

    private func target(_ windows: [CGRect]) -> CGDirectDisplayID? {
        WindowFollow.target(windows: windows, current: 1, displays: displays)
    }

    func testFollowsOnlyWhenNothingIsVisibleHere() {
        XCTAssertEqual(target([right]), 2)
        XCTAssertEqual(target([left, right]), 3, "取最前窗口所在的屏")
        XCTAssertNil(target([right, here]), "当前屏还有窗口就不切")
        XCTAssertNil(target([]))
        XCTAssertNil(target([CGRect(x: 1600, y: 0, width: 20, height: 20)]), "忽略极小的辅助窗口")
        XCTAssertNil(target([CGRect(x: 9000, y: 9000, width: 800, height: 600)]), "不在任何屏上")
        // 跨屏：露出 30% 算看得见，露出 5% 不算。
        XCTAssertNil(target([CGRect(x: 1200, y: 100, width: 800, height: 600)]))
        XCTAssertEqual(target([CGRect(x: 1400, y: 100, width: 800, height: 600)]), 2)
    }

    func testMessageFitsNativeTextLimit() throws {
        let text = WindowFollow.message(displayKey: UUID().uuidString.lowercased())
        XCTAssertLessThan(text.utf8.count, 128)
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(text.utf8)))
    }

    func testReportsLeftReleaseAndFirstKeyDownOnly() {
        let session = PlatformInputSession(bounds: CGRect(x: 0, y: 0, width: 1001, height: 1001)) { _ in }
        var actions = [CGPoint?]()
        session.onUserAction = { actions.append($0) }
        func button(_ tag: UInt8, _ code: UInt8) { session.handleDirect(Data([tag, 0, code, 0, 0, 0, 0, 0, 0, 0, 0])) }
        button(2, 0); button(3, 0)
        button(2, 2); button(3, 2)
        XCTAssertEqual(actions, [CGPoint(x: 0, y: 0)])
        for json in [#"{"type":"key","action":"down","code":"Tab"}"#, #"{"type":"key","action":"down","code":"Tab","repeat":true}"#,
                     #"{"type":"key","action":"up","code":"Tab"}"#] { session.handleDirect(Data(json.utf8)) }
        XCTAssertEqual(actions, [CGPoint(x: 0, y: 0), nil])
    }
}
