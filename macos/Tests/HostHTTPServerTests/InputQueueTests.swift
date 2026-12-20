import XCTest
@testable import TailRemote

final class InputQueueTests: XCTestCase {
    func testCallbackAlreadyTakenWhenSessionCloses() {
        let input = SessionInputQueue()
        var events = [String]()
        var delivered = 0
        let callback = {
            input.enqueue(release: { delivered += 1 }) { events.append("down") }
        }
        callback()
        input.close { events.append("up") }
        // 网络线程已取得回调，但在释放之后才真正入队。
        callback()
        input.close { events.append("duplicate") }
        XCTAssertEqual(events, ["down", "up"])
        XCTAssertEqual(delivered, 2)
    }

    @MainActor func testInputBurstPreservesReleaseCapacityAndReturnsBudget() throws {
        let session = try TailRTCBackend(useSystemAudioCapture: false).makeSession()
        defer { session.close() }
        var releases = [() -> Void]()
        var accepted = [Data]()
        session.onInputDataChannelMessage = { data, release in
            accepted.append(data)
            releases.append(release)
        }
        func send(_ data: Data) { data.withUnsafeBytes { session.receiveDataChannelMessage($0) } }
        let move = Data([1] + Array(repeating: UInt8(0), count: 9))
        for _ in 0..<256 { send(move) }
        XCTAssertEqual(accepted.count, 224)
        let endings = [Data([6, 0, 0, 4] + "KeyA".utf8), Data([3] + Array(repeating: UInt8(0), count: 10)),
                       Data([8, 4, 0, 0, 0, 0, 0, 0, 0, 0]), Data([9, 4, 0, 0, 0, 0, 0, 0, 0, 0]),
                       Data(#"{"type":"key","action":"up","code":"KeyA"}"#.utf8)]
        endings.forEach(send)
        XCTAssertEqual(Array(accepted.dropFirst(224)), endings)
        for _ in 0..<32 { send(endings[0]) }
        XCTAssertEqual(accepted.count, 256)
        XCTAssertGreaterThan(session.stateLock.withLock { $0.lastInboundActivityNs }, 0)
        releases.forEach { $0() }
        XCTAssertEqual(session.stateLock.withLock { $0.pendingInboundDCItems }, 0)
        XCTAssertEqual(session.stateLock.withLock { $0.pendingInboundDCBytes }, 0)
    }
}
