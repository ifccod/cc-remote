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

    /// 麦克风的声音不占键鼠的预算；键鼠队列满了，声音照样能到。
    @MainActor func testMicrophoneBypassesInputQueue() throws {
        let session = try TailRTCBackend(useSystemAudioCapture: false).makeSession()
        defer { session.close() }
        var inputs = 0, mic = 0
        session.onInputDataChannelMessage = { _, _ in inputs += 1 } // 不归还预算
        session.onMicPacket = { _ in mic += 1 }
        func send(_ data: Data) { data.withUnsafeBytes { session.receiveDataChannelMessage($0) } }
        let voice = Data([0x0B, 0, 1, 1, 0xF8, 0xFF, 0xFE])
        for _ in 0..<1_000 { send(voice) }
        XCTAssertEqual(session.stateLock.withLock { $0.pendingInboundDCItems }, 0)
        for _ in 0..<256 { send(Data([1] + Array(repeating: UInt8(0), count: 9))) }
        send(voice)
        XCTAssertEqual(inputs, 224)
        XCTAssertEqual(mic, 1_001)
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
